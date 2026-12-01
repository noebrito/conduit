import SwiftUI

/// Reusable Test Connection button + result display.
///
/// Used in both onboarding (WebhookSetupStepView) and Settings.
struct WebhookTestView: View {
    let isTesting: Bool
    let result: WebhookTester.Result?
    let onTest: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: onTest) {
                HStack(spacing: 8) {
                    if isTesting {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "bolt.horizontal")
                    }
                    Text(isTesting ? "Testing…" : "Test Connection")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isTesting)
            .accessibilityLabel("Test webhook connection")
            .accessibilityHint("Sends a test payload to verify the webhook URL and token are correct")

            if let result {
                HStack(spacing: 6) {
                    Image(systemName: result.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.isSuccess ? .green : .red)
                    Text(result.summary)
                        .font(.subheadline)
                        .foregroundStyle(result.isSuccess ? Color.primary : Color.red)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    result.isSuccess
                        ? "Connection successful. \(result.summary)"
                        : "Connection failed. \(result.summary)"
                )

                if let reply = result.receiverReply {
                    ReceiverReplyText(reply: reply)
                }
            }
        }
    }
}

/// The receiver's own reply to a failed request, shown as plain text (never
/// rendered as markup). Used by Test Connection and the batch detail.
struct ReceiverReplyText: View {
    let reply: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Server replied")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: reply)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Server replied: \(reply)")
    }
}
