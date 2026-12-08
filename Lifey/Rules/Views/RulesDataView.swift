import SwiftUI

/// Settings for the rules assistant: what data is installed, updating it, and where it came from.
struct RulesDataView: View {
    @Environment(\.dismiss) private var dismiss
    /// Owned by the app, so an update keeps going if this sheet is closed.
    @Environment(UpdateModel.self) private var updates
    @State private var info: DatabaseInfo?
    @State private var loadError: String?
    @State private var confirmRevert = false
    private let availability = AssistantAvailability.current

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Text("Rules data")
                        .font(.tally(26, weight: .heavy))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .black))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Theme.surfaceHigh))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)

                SectionCard(title: "Assistant") {
                    switch availability {
                    case .available:
                        StatusLine(symbol: "checkmark.circle.fill", tint: Color(hex: 0x3DDC97),
                                   text: "Apple's on-device model is ready.")
                    case .unavailable(let reason):
                        StatusLine(symbol: "exclamationmark.triangle.fill", tint: Color(hex: 0xFFB454), text: reason)
                    }
                    Note("Questions are answered on this device from the data below. Nothing you type or say leaves the phone, and the chat works with no connection.")
                }

                SectionCard(title: "Installed data") {
                    if let info {
                        InfoRow(label: "Comprehensive Rules", value: "Effective \(info.rulesEffective)")
                        InfoRow(label: "Rules and subrules", value: info.ruleCount.formatted())
                        InfoRow(label: "Cards", value: info.cardCount.formatted())
                        InfoRow(label: "Rulings", value: info.rulingCount.formatted())
                        InfoRow(label: "Card data from", value: info.cardsUpdated)
                        InfoRow(label: "Copy in use", value: info.isDownloaded ? "Downloaded update" : "Came with Lifey")
                    } else if let loadError {
                        StatusLine(symbol: "xmark.octagon.fill", tint: Theme.danger, text: loadError)
                    } else {
                        ProgressView().tint(Theme.textSecondary).frame(maxWidth: .infinity)
                    }
                }

                SectionCard(title: "Update", subtitle: "The only part of Lifey that uses the internet") {
                    updateControls
                    Note("Downloads the latest Comprehensive Rules from Wizards of the Coast and card text and rulings from Scryfall (about 35 MB), then rebuilds the database on this phone. The current data stays in use until the new copy is complete and checked. Wi-Fi recommended.")
                }

                SectionCard(title: "Sources and licences") {
                    LicenceBlock(
                        title: "Magic: The Gathering Comprehensive Rules",
                        text: "Published by Wizards of the Coast LLC at magic.wizards.com/en/rules. © Wizards of the Coast LLC. Included unchanged as reference text under the Wizards of the Coast Fan Content Policy.")
                    LicenceBlock(
                        title: "Card Oracle text and rulings",
                        text: "From Scryfall's free bulk data (scryfall.com/docs/api). Card names, Oracle text and official rulings are © Wizards of the Coast LLC; Scryfall makes the data available for use in free projects under its API terms. Lifey is not produced by or endorsed by Scryfall.")
                    LicenceBlock(
                        title: "Wizards of the Coast Fan Content Policy",
                        text: "Lifey is unofficial Fan Content permitted under the Fan Content Policy. Not approved/endorsed by Wizards. Portions of the materials used are property of Wizards of the Coast. ©Wizards of the Coast LLC.")
                    LicenceBlock(
                        title: "Answers",
                        text: "Written by Apple's on-device Foundation Model, from the rules and rulings above. They can be wrong or incomplete. Check the listed sources, and at a tournament the judge's ruling is the one that counts.")
                    HStack(spacing: 14) {
                        Link("Fan Content Policy", destination: URL(string: "https://company.wizards.com/en/legal/fancontentpolicy")!)
                        Link("Scryfall API terms", destination: URL(string: "https://scryfall.com/docs/api")!)
                    }
                    .font(.tally(13, weight: .bold))
                    .tint(Color(hex: 0x4CC9F0))
                }
            }
            .padding(16)
        }
        .background(Theme.surface.ignoresSafeArea())
        .task(id: updates.dataVersion) { await load() }
        .confirmationDialog(
            "Delete the downloaded update and go back to the rules that came with Lifey?",
            isPresented: $confirmRevert,
            titleVisibility: .visible
        ) {
            Button("Use built-in data", role: .destructive) { updates.revert() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func load() async {
        do {
            info = try await ReferenceStore.shared.info()
            loadError = nil
        } catch {
            info = nil
            loadError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var updateControls: some View {
        switch updates.phase {
        case .idle, .failed, .finished, .upToDate:
            if case .failed(let message) = updates.phase {
                StatusLine(symbol: "xmark.octagon.fill", tint: Theme.danger, text: message)
            }
            if updates.phase == .upToDate {
                StatusLine(symbol: "checkmark.circle.fill", tint: Color(hex: 0x3DDC97), text: "Your rules data is up to date.")
            }
            if updates.phase == .finished {
                StatusLine(symbol: "checkmark.circle.fill", tint: Color(hex: 0x3DDC97), text: "Rules data updated.")
            }
            SecondaryButton(title: "Check for updates", symbol: "arrow.triangle.2.circlepath", tint: Color(hex: 0x4CC9F0)) {
                updates.check()
            }
        case .checking:
            StatusLine(progress: true, text: "Checking…")
        case .available(let check):
            VStack(alignment: .leading, spacing: 4) {
                if check.rulesChanged {
                    Text("New Comprehensive Rules: \(check.rulesFile)")
                }
                if check.cardsChanged {
                    Text("New card data and rulings from \(check.oracleUpdated)")
                }
                Text("Download about \(DataUpdater.megabytes(check.downloadSize)).")
                    .foregroundStyle(Theme.textSecondary)
            }
            .font(.tally(14, weight: .medium))
            .foregroundStyle(Theme.textPrimary)
            PrimaryButton(title: "Update now", symbol: "arrow.down.circle.fill", tint: Color(hex: 0x4CC9F0)) {
                updates.install(check)
            }
        case .updating(let stage):
            HStack {
                StatusLine(progress: true, text: stage)
                Spacer()
                Button("Cancel") { updates.cancel() }
                    .font(.tally(14, weight: .bold))
                    .tint(Theme.danger)
            }
            Note("Keep Lifey open until this finishes. It can take a minute or two.")
        }

        if info?.isDownloaded == true && !updates.isBusy {
            SecondaryButton(title: "Use built-in data", symbol: "arrow.uturn.backward", tint: Theme.danger) {
                confirmRevert = true
            }
        }
    }
}

// MARK: - Pieces

private struct StatusLine: View {
    var symbol: String = ""
    var tint: Color = Theme.textSecondary
    var progress = false
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if progress {
                ProgressView().tint(Theme.textSecondary)
            } else {
                Image(systemName: symbol).foregroundStyle(tint)
            }
            Text(text)
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.tally(14, weight: .semibold))
    }
}

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label).foregroundStyle(Theme.textSecondary)
            Spacer()
            Text(value).foregroundStyle(Theme.textPrimary).multilineTextAlignment(.trailing)
        }
        .font(.tally(14, weight: .semibold))
    }
}

private struct LicenceBlock: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.tally(14, weight: .heavy))
                .foregroundStyle(Theme.textPrimary)
            Text(text)
                .font(.tally(13, weight: .regular))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.tally(12, weight: .regular))
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
