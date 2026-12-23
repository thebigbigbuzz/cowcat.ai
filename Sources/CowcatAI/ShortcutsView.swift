import SwiftUI

struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss

    private let groups: [(String, [(String, String)])] = [
        ("Windows & panes", [
            ("Cmd+N", "New chat"),
            ("Shift+Cmd+N", "New window"),
            ("Cmd+T", "New window tab"),
            ("Cmd+W", "Close window"),
            ("Cmd+`", "Cycle windows"),
            ("Ctrl+Cmd+F", "Enter full screen"),
        ]),
        ("Workspace tools", [
            ("Shift+Cmd+M", "Open Markdown viewer"),
            ("Shift+Cmd+K", "Open Settings on the Skills tab"),
            ("Shift+Cmd+L", "Open Models: This Mac & LM Link"),
            ("Shift+Cmd+R", "Open Data Mining"),
            ("Shift+Cmd+D", "Open Dispatcher dashboard"),
            ("Option+Cmd+/", "Show keyboard shortcuts"),
        ]),
        ("Chat", [
            ("Cmd+Enter", "Send message"),
            ("Shift+Cmd+A", "Show or hide the activity panel"),
            ("Esc", "Close a sheet or deny an approval"),
        ]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SheetTitle(systemImage: "keyboard", title: "Keyboard Shortcuts")
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            Divider().overlay(AppTheme.separator)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(group.0.uppercased())
                                .font(AppTheme.Text.labelStrong)
                                .foregroundStyle(AppTheme.accent)
                            ForEach(group.1, id: \.0) { shortcut in
                                HStack(spacing: 12) {
                                    Text(shortcut.0)
                                        .font(AppTheme.Text.labelStrong)
                                        .foregroundStyle(AppTheme.textPrimary)
                                        .frame(width: 72, alignment: .leading)
                                    Text(shortcut.1)
                                        .font(AppTheme.Text.body)
                                        .foregroundStyle(AppTheme.textSecondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(AppTheme.elevated,
                                            in: RoundedRectangle(cornerRadius: AppTheme.Radius.chip))
                            }
                        }
                    }
                    Text("Shortcuts are also available from the menu bar and the Tools menu.")
                        .font(AppTheme.Text.label)
                        .foregroundStyle(AppTheme.textTertiary)
                }
                .padding(18)
            }
        }
        .frame(minWidth: 520, minHeight: 460)
        .background(AppTheme.surface)
        .foregroundStyle(AppTheme.textPrimary)
        .preferredColorScheme(.dark)
        .tint(AppTheme.accent)
    }
}
