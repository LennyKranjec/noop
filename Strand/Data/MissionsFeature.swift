import Foundation

// MissionsFeature.swift — the one switch for missions, quests and their XP (owner, 2026-12: "turn missions off
// completely"). Off: nothing new is generated, no quest or plan pop-up is shown, and Home shows none of their
// indicators. The stores and their data stay; set `enabled` back to true to bring it all back.
enum MissionsFeature {
    static let enabled = false
}
