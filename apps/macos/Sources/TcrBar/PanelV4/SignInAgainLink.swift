import SwiftUI

/// `sign in again by 31 Jan`, in the warning ink: an account whose login ends within a week
/// says so, and a click starts the re-login the actions menu has. It is its own control, over
/// the line's menu and not in it: a click inside a menu's label only opens the menu.
struct SignInAgainLink: View {
    let text: String
    /// The account's name, spoken with the link: a list may hold several.
    let account: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(V4.font(V4.lineSignalSize))
                .foregroundStyle(Tok.near)
                .lineLimit(1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("This login ends then. Signs \(account) in again, in your browser.")
        .accessibilityLabel("\(account): \(text)")
    }
}
