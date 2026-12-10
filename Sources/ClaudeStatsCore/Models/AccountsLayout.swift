import Foundation

/// How the popover arranges the accounts one poll found: which accounts get a
/// full block, in what order, which get a dimmed line, and whether the popover
/// needs two columns.
///
/// The default login always has a block, whatever state cswap lists it in,
/// because its block is filled from the hook-then-backup ladder. Every other
/// account follows the state its entry carries. A default login cswap does not
/// list (one it doesn't manage) gets the first block, ahead of the cswap
/// accounts.
public struct AccountsLayout: Sendable, Equatable {
    public enum Block: Sendable, Equatable {
        /// The login Claude Code uses, drawn from the model's own snapshot.
        case defaultAccount
        /// Another cswap account, drawn from its entry.
        case account(CswapAccountEntry)
    }

    /// Full blocks in cswap slot order. Never empty: the default account is
    /// always among them.
    public let blocks: [Block]
    /// Accounts with no block, in slot order. They sit under the blocks.
    public let dimmedLines: [CswapAccountEntry]

    public init(_ reading: CswapAccountsReading) {
        var blocks: [Block] = []
        var dimmed: [CswapAccountEntry] = []
        var placedDefault = reading.defaultEntry == nil
        if placedDefault { blocks.append(.defaultAccount) }
        for entry in reading.entries {
            if entry.isDefault {
                // Only the first default entry places the block, the same one
                // `defaultEntry` picks. A repeated default flag adds no second
                // block and no dimmed line.
                if !placedDefault {
                    blocks.append(.defaultAccount)
                    placedDefault = true
                }
            } else if entry.isFullBlock {
                blocks.append(.account(entry))
            } else {
                dimmed.append(entry)
            }
        }
        self.blocks = blocks
        self.dimmedLines = dimmed
    }

    /// Two columns once there are two full blocks. A lone block, with any
    /// dimmed lines under it, is today's single column.
    public var isTwoColumn: Bool { blocks.count >= 2 }
}
