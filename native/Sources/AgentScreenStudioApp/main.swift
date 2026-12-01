import AppKit
import SwiftUI

private func printStudioHelp() {
    let help = """
    AgentScreenStudio — macOS native desktop & menubar studio for Agent Screen Studio

    Usage:
      AgentScreenStudio                 Launch desktop studio & menubar app
      AgentScreenStudio --self-test     Run headless deterministic self-tests
      AgentScreenStudio --generate-iconset <dir>
      AgentScreenStudio --help          Show this help text
    """
    Swift.print(help)
}

@MainActor
final class StudioAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

private struct StudioCommands: Commands {
    @ObservedObject var viewModel: StudioViewModel
    @FocusedValue(\.studioActions) private var studioActions

    var body: some Commands {
        CommandMenu("制作台") {
            Button("录制") {
                if let studioActions {
                    studioActions.navigateTo(.recorder)
                } else {
                    viewModel.selectedSection = .recorder
                }
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("剪辑") {
                if let studioActions {
                    studioActions.navigateTo(.sessions)
                } else {
                    viewModel.selectedSection = .sessions
                }
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("设置与 MCP") {
                if let studioActions {
                    studioActions.navigateTo(.environment)
                } else {
                    viewModel.selectedSection = .environment
                }
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            Button("刷新状态与列表") {
                viewModel.refreshAll()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Divider()

            Button("框选并录制…") { viewModel.selectRegionAndRecord() }
                .disabled(viewModel.recordingState.isBusy)

            if viewModel.recordingState.isRecording {
                Button("打焦点标记") {
                    viewModel.markQuickFocusAtCenterOrCursor()
                }
                .keyboardShortcut("m", modifiers: .command)

                Button("切回全景") {
                    viewModel.markOverviewReset()
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("停止录制") {
                    viewModel.stopRecording()
                }
                .keyboardShortcut(".", modifiers: .command)
            } else {
                let targetMissing = viewModel.captureMode == .window
                    ? (viewModel.selectedWindow == nil)
                    : (viewModel.selectedDisplay == nil)
                Button("开始录制") {
                    viewModel.startRecording()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(viewModel.recordingState.isBusy || targetMissing || studioActions?.isEditingClip == true)
            }

            if viewModel.selectedSection == .sessions {
                Divider()

                Button(studioActions?.isEditingClip == true ? "退回成片预览" : "剪辑原片") {
                    studioActions?.toggleClipEditor()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!(studioActions?.canToggleClipEditor ?? false) && studioActions?.isEditingClip != true)

                Button("显示／隐藏导出设置") {
                    studioActions?.toggleSessionsInspector()
                }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(studioActions?.isEditingClip == true || viewModel.selectedSession == nil)
            }
        }
    }
}

struct AgentScreenStudioSwiftUIApp: App {
    @NSApplicationDelegateAdaptor(StudioAppDelegate.self) private var appDelegate
    @StateObject private var viewModel = StudioViewModel()

    var body: some Scene {
        Window("Agent Screen Studio", id: "main-studio") {
            MainStudioView(viewModel: viewModel)
                .onAppear { viewModel.installRecordingShortcuts() }
        }
        .defaultSize(width: 1280, height: 800)
        .defaultLaunchBehavior(.presented)
        .commands {
            StudioCommands(viewModel: viewModel)
        }

        MenuBarExtra(
            "Agent Screen Studio",
            systemImage: viewModel.recordingState.isRecording ? "record.circle.fill" : "record.circle"
        ) {
            MenuBarControlView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)
    }
}

let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    printStudioHelp()
    exit(0)
}

if args.contains("--self-test") {
    exit(await AppSelfTest.run())
}

if let iconIdx = args.firstIndex(of: "--generate-iconset") {
    guard iconIdx + 1 < args.count else {
        FileHandle.standardError.write(Data("Missing directory after --generate-iconset\n".utf8))
        exit(2)
    }
    let dirURL = URL(fileURLWithPath: args[iconIdx + 1], isDirectory: true)
    do {
        try AppIconGenerator.generateIconset(at: dirURL)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Icon generation failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

AgentScreenStudioSwiftUIApp.main()
