import ArityCore
import SwiftUI

@main
struct ArityApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup("Arity") {
            ContentView()
                .environment(store)
                .frame(minWidth: 760, minHeight: 480)
                .task {
                    store.start()
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Thread") {
                    store.openNewThreadSheet()
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    store.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("Thread") {
                Button("Review Changes") {
                    store.openDiffSheet()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(store.selectedSummary?.sourceDir == nil)

                Divider()

                Button("Stop Turn") {
                    store.stopSelectedThread()
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!store.canStopSelectedThread)

                Button("Resume Turn") {
                    store.resumeSelectedThread()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!store.canResumeSelectedThread)

                Button("Fork from Selected Entry") {
                    store.forkSelectedEntry()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!store.canForkSelectedEntry)
            }
        }
    }
}

struct ContentView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Group {
            if let initError = store.initError {
                initFailureView(initError)
            } else {
                shell
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private var shell: some View {
        @Bindable var store = store
        return NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 210, ideal: 250, max: 340)
        } detail: {
            if store.selectedThreadId != nil {
                ThreadView()
            } else {
                emptyDetail
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    store.openNewThreadSheet()
                } label: {
                    Label("New Thread", systemImage: "square.and.pencil")
                }
                .accessibilityLabel("New Thread")
                .help("New Thread (⌘N)")
            }
            ToolbarItem(placement: .automatic) {
                Button {
                    store.openSettings()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityLabel("Settings")
                .help("Providers, API keys, and diagnostics (⌘,)")
            }
        }
        .sheet(isPresented: $store.showNewThreadSheet, onDismiss: {
            store.newThreadSheetDismissed()
        }) {
            NewThreadSheet()
                .environment(store)
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsView()
                .environment(store)
        }
        .sheet(isPresented: $store.showDiffSheet) {
            DiffSheet()
                .environment(store)
        }
    }

    private func initFailureView(_ message: String) -> some View {
        VStack(spacing: 14) {
            ContentUnavailableView(
                "Arity Couldn't Start",
                systemImage: "exclamationmark.triangle",
                description: Text(message)
            )
            VStack(spacing: 4) {
                Text("Data Directory")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(store.dataDirPath.isEmpty ? "Unknown" : store.dataDirPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("init-failure-view")
    }

    private var emptyDetail: some View {
        VStack(spacing: 16) {
            ContentUnavailableView(
                "No Thread Selected",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Pick a thread in the sidebar or create a new one (⌘N).")
            )
            Button("New Thread", systemImage: "square.and.pencil") {
                store.openNewThreadSheet()
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("New Thread")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
