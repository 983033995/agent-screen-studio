#!/usr/bin/env node
/**
 * Assemble a fully self-contained stdio MCP runtime for the .app bundle.
 *
 * The bundle layout is:
 *   <dest>/index.js                 (compiled MCP entry, `main`)
 *   <dest>/export-session.js        (same dist, kept for parity/debugging)
 *   <dest>/node_modules/...         (locked transitive runtime deps + workspace pkgs)
 *
 * pnpm `deploy` copies the exact versions from pnpm-lock.yaml into a virtual
 * store, then we strip install-only artifacts, rewrite nothing, and fail the
 * build if any symlink is absolute or escapes the destination directory.
 *
 * Usage:
 *   node scripts/bundle-mcp-runtime.mjs \
 *     --workspace-root <repo> \
 *     --dest <app>/Contents/Resources/pipeline/mcp \
 *     [--pnpm pnpm] [--offline]
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

function parseArgs(argv) {
  const args = { offline: true, pnpm: process.env.PNPM_BIN || "pnpm" };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    switch (arg) {
      case "--workspace-root":
        args.workspaceRoot = argv[++i];
        break;
      case "--dest":
        args.dest = argv[++i];
        break;
      case "--pnpm":
        args.pnpm = argv[++i];
        break;
      case "--no-offline":
        args.offline = false;
        break;
      case "--help":
      case "-h":
        console.log(
          "usage: bundle-mcp-runtime.mjs --workspace-root <repo> --dest <dir> [--pnpm <bin>] [--no-offline]"
        );
        process.exit(0);
        break;
      default:
        throw new Error(`unknown argument: ${arg}`);
    }
  }
  if (!args.workspaceRoot || !args.dest) {
    throw new Error("--workspace-root and --dest are required");
  }
  args.workspaceRoot = path.resolve(args.workspaceRoot);
  args.dest = path.resolve(args.dest);
  return args;
}

const TEXT_EXTENSIONS = new Set([
  ".js",
  ".mjs",
  ".cjs",
  ".json",
  ".md",
  ".txt",
  ".sh",
  ".ts",
  ".d.ts",
  ".yml",
  ".yaml",
  ".map",
]);

function isTextFile(file) {
  if (file.endsWith(".d.ts")) return true;
  return TEXT_EXTENSIONS.has(path.extname(file).toLowerCase());
}

function walkFiles(root, visit) {
  const stack = [root];
  while (stack.length > 0) {
    const current = stack.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const full = path.join(current, entry.name);
      if (entry.isDirectory()) {
        stack.push(full);
      } else {
        visit(full, entry);
      }
    }
  }
}

function removeInstallOnlyArtifacts(nodeModulesDir) {
  // pnpm `deploy` keeps source, tsconfigs, tests and .bin shims; none are
  // needed at runtime and .bin shims embed absolute build paths.
  const workspaceScope = path.join(nodeModulesDir, "@agent-screen-studio");
  if (fs.existsSync(workspaceScope)) {
    for (const name of fs.readdirSync(workspaceScope)) {
      const pkgDir = path.join(workspaceScope, name);
      if (!fs.statSync(pkgDir).isDirectory()) continue;
      for (const artifact of ["src", "tsconfig.json"]) {
        fs.rmSync(path.join(pkgDir, artifact), { recursive: true, force: true });
      }
    }
  }

  const binDirs = [];
  walkFiles(nodeModulesDir, (file) => {
    const base = path.basename(file);
    if (/\.test\.(js|d\.ts)(\.map)?$/.test(base)) {
      fs.rmSync(file, { force: true });
    }
  });
  // Collect .bin directories separately so we can remove them depth-first.
  const stack = [nodeModulesDir];
  while (stack.length > 0) {
    const current = stack.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue;
      const full = path.join(current, entry.name);
      if (entry.name === ".bin") {
        binDirs.push(full);
      } else {
        stack.push(full);
      }
    }
  }
  for (const dir of binDirs) fs.rmSync(dir, { recursive: true, force: true });
  fs.rmSync(path.join(nodeModulesDir, ".modules.yaml"), { force: true });
  // pnpm's deployment-only lockfile records absolute workspace locations.
  // Dependencies are already installed; the checked-in source lockfile remains authoritative.
  fs.rmSync(path.join(nodeModulesDir, ".pnpm", "lock.yaml"), { force: true });
}

function pruneEscapingSymlinks(root) {
  // pnpm's legacy deploy leaves a hoisted self-link back to the source
  // workspace (e.g. .../.pnpm/node_modules/@agent-screen-studio/mcp-server).
  // Nothing at runtime imports the package by name, so drop such links rather
  // than shipping a pointer into the build machine.
  const removed = [];
  const stack = [root];
  while (stack.length > 0) {
    const current = stack.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const full = path.join(current, entry.name);
      if (entry.isSymbolicLink()) {
        const target = fs.readlinkSync(full);
        const resolved = path.isAbsolute(target)
          ? path.resolve(target)
          : path.resolve(path.dirname(full), target);
        if (path.isAbsolute(target) || (resolved !== root && !resolved.startsWith(root + path.sep))) {
          fs.rmSync(full, { force: true });
          removed.push(`${path.relative(root, full)} -> ${target}`);
        }
      } else if (entry.isDirectory()) {
        stack.push(full);
      }
    }
  }
  return removed;
}

function assertRelativeContainedSymlinks(root) {
  const offenders = [];
  let count = 0;
  const stack = [root];
  while (stack.length > 0) {
    const current = stack.pop();
    for (const entry of fs.readdirSync(current, { withFileTypes: true })) {
      const full = path.join(current, entry.name);
      if (entry.isSymbolicLink()) {
        count += 1;
        const target = fs.readlinkSync(full);
        if (path.isAbsolute(target)) {
          offenders.push(`${full} -> ${target} (absolute)`);
          continue;
        }
        const resolved = path.resolve(path.dirname(full), target);
        if (resolved !== root && !resolved.startsWith(root + path.sep)) {
          offenders.push(`${full} -> ${target} (escapes bundle)`);
        }
      } else if (entry.isDirectory()) {
        stack.push(full);
      }
    }
  }
  if (offenders.length > 0) {
    throw new Error(`invalid symlinks:\n  ${offenders.join("\n  ")}`);
  }
  return count;
}

function assertNoBuildPathLeaks(root, forbiddenPaths) {
  const leaks = [];
  walkFiles(root, (file, entry) => {
    if (!entry.isFile() || !isTextFile(file)) return;
    const stat = fs.statSync(file);
    if (stat.size > 2 * 1024 * 1024) return;
    const text = fs.readFileSync(file, "utf8");
    for (const needle of forbiddenPaths) {
      if (needle && text.includes(needle)) leaks.push(`${file} contains ${needle}`);
    }
  });
  if (leaks.length > 0) {
    throw new Error(`build-path leaks:\n  ${leaks.join("\n  ")}`);
  }
}

function copyTree(src, dest) {
  fs.cpSync(src, dest, {
    recursive: true,
    verbatimSymlinks: true,
    preserveTimestamps: true,
    force: true,
  });
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const deployed = fs.mkdtempSync(path.join(os.tmpdir(), "ass-mcp-deploy-"));

  try {
    console.log(`[bundle-mcp] deploying locked runtime deps -> ${deployed}`);
    const deployArgs = ["--filter", "@agent-screen-studio/mcp-server", "deploy", "--prod"];
    if (args.offline) deployArgs.push("--offline");
    deployArgs.push(deployed);
    const result = spawnSync(args.pnpm, deployArgs, {
      cwd: args.workspaceRoot,
      stdio: "inherit",
      env: process.env,
    });
    if (result.error) throw result.error;
    if (result.status !== 0) {
      throw new Error(`pnpm deploy failed with exit code ${result.status}`);
    }

    const distSrc = path.join(deployed, "dist");
    const modulesSrc = path.join(deployed, "node_modules");
    for (const required of [
      path.join(distSrc, "index.js"),
      path.join(distSrc, "export-session.js"),
      path.join(modulesSrc, "@modelcontextprotocol", "sdk", "package.json"),
      path.join(modulesSrc, "zod", "package.json"),
    ]) {
      if (!fs.existsSync(required)) {
        throw new Error(`pnpm deploy output missing required file: ${required}`);
      }
    }

    fs.rmSync(args.dest, { recursive: true, force: true });
    fs.mkdirSync(args.dest, { recursive: true });
    copyTree(distSrc, args.dest);
    copyTree(modulesSrc, path.join(args.dest, "node_modules"));

    for (const testFile of fs.readdirSync(args.dest)) {
      if (/\.test\.(js|d\.ts)(\.map)?$/.test(testFile)) {
        fs.rmSync(path.join(args.dest, testFile), { force: true });
      }
    }
    removeInstallOnlyArtifacts(path.join(args.dest, "node_modules"));

    fs.writeFileSync(
      path.join(args.dest, "package.json"),
      `${JSON.stringify(
        {
          name: "agent-screen-studio-mcp-bundled",
          private: true,
          type: "module",
          main: "./index.js",
        },
        null,
        2
      )}\n`
    );

    const removedLinks = pruneEscapingSymlinks(args.dest);
    if (removedLinks.length > 0) {
      console.log(
        `[bundle-mcp] dropped ${removedLinks.length} install-time link(s) that escaped the bundle:\n  ` +
          removedLinks.join("\n  ")
      );
    }

    const linkCount = assertRelativeContainedSymlinks(args.dest);
    assertNoBuildPathLeaks(args.dest, [deployed, args.workspaceRoot]);
    const entry = path.join(args.dest, "index.js");
    if (!fs.existsSync(entry)) throw new Error(`missing bundle entry: ${entry}`);
    console.log(`[bundle-mcp] OK: ${entry} (${linkCount} relative symlinks)`);
    console.log(`[bundle-mcp] bundled entry: ${entry}`);
  } finally {
    fs.rmSync(deployed, { recursive: true, force: true });
  }
}

try {
  main();
} catch (err) {
  console.error(`[bundle-mcp] FAILED: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
}
