import GrokDeskCore
import SwiftUI

/// What stands between this Mac and a first message, and the way past it:
/// Grok Build is not installed, or nobody is signed in to it. Shows nothing
/// once both are in order.
struct SetupGuide: View {
    @ObservedObject var model: AppModel
    @Environment(\.deskStyle) private var style
    @State private var copied = false

    private var palette: DeskPalette { style.palette }

    var body: some View {
        if !model.grokInstalled {
            card { install }
        } else if !model.signedIn {
            card { signIn }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(palette.accent)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 9) { content() }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(RPC.text("setup-notice"))
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.ui(13, .semibold))
            .foregroundStyle(palette.primary)
            .accessibilityAddTraits(.isHeader)
    }

    private func words(_ text: String) -> some View {
        Text(text)
            .font(.ui(12.5))
            .foregroundStyle(palette.secondary)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func aside(_ text: String) -> some View {
        Text(text)
            .font(.ui(11.5))
            .foregroundStyle(palette.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Not installed

    @ViewBuilder
    private var install: some View {
        title("Grok Build is not installed")
        words("\(Product.name) is a window onto Grok Build, xAI's command-line coding agent, and needs it on this Mac. To install it, paste this line into Terminal and press Return. \(Product.name) notices when it is there.")
        HStack(spacing: 8) {
            Text(verbatim: GrokBinary.installCommand)
                .font(style.mono())
                .foregroundStyle(palette.primary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityLabel("Install command")
                .accessibilityValue(GrokBinary.installCommand)
            Spacer(minLength: 4)
            Button(copied ? "Copied" : "Copy") {
                model.copyInstallCommand()
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    copied = false
                }
            }
            .buttonStyle(QuietButtonStyle())
            .accessibilityLabel("Copy the install command")
            .accessibilityIdentifier(RPC.text("copy-install"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.code)
        )
        HStack(spacing: 8) {
            Button("Open Terminal") { model.openTerminal() }
                .buttonStyle(InkButtonStyle())
                .accessibilityIdentifier(RPC.text("open-terminal"))
            Button("Installation Guide") { model.openInstallGuide() }
                .buttonStyle(QuietButtonStyle())
            Button("Check Again") { model.checkSetup() }
                .buttonStyle(QuietButtonStyle())
        }
        if let problem = model.setupProblem {
            Text(verbatim: problem)
                .font(.ui(12))
                .foregroundStyle(palette.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 4) {
            aside("Installed already, somewhere it was not looked for?")
            Button("Choose It…") { model.locateGrok() }
                .buttonStyle(.plain)
                .font(.ui(11.5, .medium))
                .foregroundStyle(palette.secondary)
                .underline()
                .accessibilityIdentifier(RPC.text("locate-grok"))
        }
    }

    // MARK: Not signed in

    @ViewBuilder
    private var signIn: some View {
        switch model.signInProgress {
        case nil:
            title(model.signInRefused ? "Grok needs you to sign in again" : "Grok is not signed in")
            words(model.signInRefused
                ? "The sign-in Grok had saved is no longer accepted. Sign in with your xAI account: a page opens in your browser, and \(Product.name) carries on when you have finished there."
                : "Sign in with your xAI account. A page opens in your browser, and \(Product.name) carries on when you have finished there.")
            HStack(spacing: 8) {
                Button("Sign In…") { model.signIn() }
                    .buttonStyle(InkButtonStyle())
                    .accessibilityIdentifier(RPC.text("sign-in"))
                Button("Check Again") { model.checkSetup() }
                    .buttonStyle(QuietButtonStyle())
            }
            aside("Or run grok login in Terminal. Either way it is the one sign-in, used here and there.")
        case .starting?:
            title("Signing in…")
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                words("Asking Grok to begin.")
            }
            Button("Cancel") { model.cancelSignIn() }
                .buttonStyle(QuietButtonStyle())
                .accessibilityIdentifier(RPC.text("sign-in-cancel"))
        case .waiting(let address)?:
            title("Finish signing in in your browser")
            words("A page has opened there. When you have signed in and approved Grok Build, this goes away by itself.")
            HStack(spacing: 8) {
                Button("Open the Page Again") { model.signIn() }
                    .buttonStyle(QuietButtonStyle())
                Button(copied ? "Copied" : "Copy Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address.absoluteString, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        copied = false
                    }
                }
                .buttonStyle(QuietButtonStyle())
                Button("Cancel") { model.cancelSignIn() }
                    .buttonStyle(QuietButtonStyle())
                    .accessibilityIdentifier(RPC.text("sign-in-cancel"))
            }
        case .failed(let why)?:
            title("Signing in did not finish")
            Text(verbatim: why)
                .font(.ui(12.5))
                .foregroundStyle(palette.danger)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Button("Try Again") {
                    model.cancelSignIn()
                    model.signIn()
                }
                .buttonStyle(InkButtonStyle())
                .accessibilityIdentifier(RPC.text("sign-in"))
                Button("Check Again") {
                    model.cancelSignIn()
                    model.checkSetup()
                }
                .buttonStyle(QuietButtonStyle())
            }
        }
    }
}
