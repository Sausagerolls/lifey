import SwiftUI

/// The table itself: one panel per seat, each rotated to face its player.
struct GameView: View {
    @EnvironmentObject private var store: GameStore
    @Environment(UpdateModel.self) private var rulesUpdates
    @State private var showMenu = false
    @State private var showDice = false
    /// The chat on screen. Presented by item so the sheet always gets the model it shows.
    @State private var presentedChat: RulesChatModel?
    /// Made on first use and kept for the whole game, so closing the chat keeps the conversation.
    @State private var rulesChat: RulesChatModel?

    private let gap: CGFloat = 5
    /// Extra room either side of the gap that holds the buttons. They overlap each panel's edge
    /// by `seamOverlap`, enough to read as sitting between the players without hiding anything.
    private let seamOverlap: CGFloat = 9
    private var seamClearance: CGFloat { SeamButtons.size / 2 - seamOverlap - gap }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(store.config.layout.slots) { slot in
                    if let player = store.player(at: slot.id) {
                        panel(for: player, slot: slot, in: geo.size)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(alignment: .topLeading) {
                seamButtons(in: geo.size)
            }
        }
        .padding(gap)
        .background(Theme.background.ignoresSafeArea())
        .onAppear { OrientationController.lock(to: store.config.layout.orientation) }
        .onChange(of: store.config.layout) { _, layout in
            OrientationController.lock(to: layout.orientation)
        }
        .sheet(isPresented: $showMenu) {
            MenuSheet(onRollDice: {
                showMenu = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    showDice = true
                }
            })
                .environmentObject(store)
                .environment(rulesUpdates)
                .presentationDetents([.medium, .large])
                .presentationBackground(Theme.surface)
        }
        .sheet(item: $presentedChat) { chat in
            RulesChatView(chat: chat)
                .presentationDetents([.large])
                .presentationBackground(Theme.surface)
        }
        .sheet(isPresented: $showDice) {
            DiceSheet()
                .environmentObject(store)
                .presentationDetents([.medium])
                .presentationBackground(Theme.surface)
        }
    }

    /// The rules and menu buttons sit in the middle of the gap between the players.
    @ViewBuilder
    private func seamButtons(in size: CGSize) -> some View {
        let seam = store.config.layout.buttonSeam
        let buttons = SeamButtons(
            axis: seam.axis,
            onRules: {
                Feedback.shared.select()
                let chat = rulesChat ?? RulesChatModel()
                rulesChat = chat
                presentedChat = chat
            },
            onMenu: {
                Feedback.shared.select()
                showMenu = true
            },
            onDice: {
                Feedback.shared.select()
                showDice = true
            }
        )
        buttons
            .fixedSize()
            .position(x: seam.center.x * size.width, y: seam.center.y * size.height)
    }

    @ViewBuilder
    private func panel(for player: Player, slot: SeatSlot, in size: CGSize) -> some View {
        let frame = CGRect(
            x: slot.rect.minX * size.width,
            y: slot.rect.minY * size.height,
            width: slot.rect.width * size.width,
            height: slot.rect.height * size.height
        ).insetBy(dx: gap, dy: gap)
        .inset(edgeOf: slot.rect, onSeam: store.config.layout.buttonSeam, by: seamClearance)

        // A panel turned on its side is laid out with its width and height swapped,
        // then rotated into place.
        let sideways = abs(slot.rotation) == 90
        let panelSize = sideways
            ? CGSize(width: frame.height, height: frame.width)
            : CGSize(width: frame.width, height: frame.height)

        PlayerPanel(player: player, seat: slot.id)
            .frame(width: max(panelSize.width, 1), height: max(panelSize.height, 1))
            .rotationEffect(.degrees(slot.rotation))
            .position(x: frame.midX, y: frame.midY)
    }
}

/// The only chrome on the table: two small buttons in the middle of the gap between players. The first opens
/// the rules chat; the second opens the table menu, and holding it jumps straight to the dice.
private struct SeamButtons: View {
    static let size: CGFloat = 46

    let axis: SeamAxis
    let onRules: () -> Void
    let onMenu: () -> Void
    let onDice: () -> Void

    var body: some View {
        let layout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: 10))
            : AnyLayout(VStackLayout(spacing: 10))
        layout {
            RailButton(symbol: "text.bubble.fill", tint: Color(hex: 0x4CC9F0), action: onRules)
                .accessibilityLabel("Rules chat")
            RailButton(symbol: "slider.horizontal.3", tint: Theme.textPrimary, action: onMenu)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.4).onEnded { _ in onDice() }
                )
                .accessibilityLabel("Table menu")
                .accessibilityHint("Hold for dice")
        }
    }
}

private struct RailButton: View {
    let symbol: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: SeamButtons.size, height: SeamButtons.size)
                .background(
                    Circle()
                        .fill(Theme.surfaceHigh.opacity(0.96))
                        .overlay(Circle().stroke(Color.white.opacity(0.12), lineWidth: 1))
                        .shadow(color: .black.opacity(0.6), radius: 10, y: 3)
                )
        }
        .buttonStyle(.plain)
    }
}

private extension CGRect {
    /// Pulls back the side of a panel that lies along the button seam.
    func inset(edgeOf unit: CGRect, onSeam seam: (center: CGPoint, axis: SeamAxis), by amount: CGFloat) -> CGRect {
        var r = self
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }
        switch seam.axis {
        case .horizontal:
            if near(unit.maxY, seam.center.y) { r.size.height -= amount }
            if near(unit.minY, seam.center.y) { r.origin.y += amount; r.size.height -= amount }
        case .vertical:
            if near(unit.maxX, seam.center.x) { r.size.width -= amount }
            if near(unit.minX, seam.center.x) { r.origin.x += amount; r.size.width -= amount }
        }
        return r
    }
}
