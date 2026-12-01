import Foundation

/// The non-prompting folder access a background reconcile of offline edits uses (`PendingEditFolderAccess`). Reads the SAME
/// persisted sidecar bookmarks `SidecarFolderAccess` keeps and starts the security scope; it NEVER calls `resolveOrRequest` or
/// shows a panel. A folder the catalog already holds open this session (D81: a folder imported by drop or Finder-open has only
/// the catalog's bookmark) counts as granted through `isCatalogFolderActive`.
///
/// Note: `SidecarFolderAccess.resolvedURL` drops a stale or mismatched bookmark as it resolves (self-healing); that is the one
/// side effect, and it only forgets a grant that no longer works.
@MainActor
final class SidecarPendingEditAccess: PendingEditFolderAccess {
    private let access: SidecarFolderAccess
    private let isCatalogFolderActive: (URL) -> Bool

    init(access: SidecarFolderAccess = SidecarFolderAccess(), isCatalogFolderActive: @escaping (URL) -> Bool = { _ in false }) {
        self.access = access
        self.isCatalogFolderActive = isCatalogFolderActive
    }

    func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant {
        if let resolved = access.resolvedURL(for: folder), resolved.startAccessingSecurityScopedResource() {
            return PendingEditFolderGrant(isGranted: true, end: { resolved.stopAccessingSecurityScopedResource() })
        }
        if isCatalogFolderActive(folder) { return PendingEditFolderGrant(isGranted: true, end: {}) }
        return .denied
    }
}
