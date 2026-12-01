import Foundation

/// The non-prompting folder access a background reconcile of offline edits uses (`PendingEditFolderAccess`). Reads the SAME
/// persisted sidecar bookmarks `SidecarFolderAccess` keeps and starts the security scope; it NEVER calls `resolveOrRequest` or
/// shows a panel. A folder the catalog already holds open this session (D81: a folder imported by drop or Finder-open has only
/// the catalog's bookmark) counts as granted through `isCatalogFolderActive`.
///
/// It resolves with `forgetOnFailure: false`: a stale or non-covering bookmark is reported as denied but never deleted, because a
/// headless pass after a volume mounts must not remove the user's folder permissions.
@MainActor
final class SidecarPendingEditAccess: PendingEditFolderAccess {
    private let access: SidecarFolderAccess
    private let isCatalogFolderActive: (URL) -> Bool

    init(access: SidecarFolderAccess = SidecarFolderAccess(), isCatalogFolderActive: @escaping (URL) -> Bool = { _ in false }) {
        self.access = access
        self.isCatalogFolderActive = isCatalogFolderActive
    }

    func beginAccess(toFolder folder: URL) async -> PendingEditFolderGrant {
        if let resolved = access.resolvedURL(for: folder, forgetOnFailure: false), resolved.startAccessingSecurityScopedResource() {
            return PendingEditFolderGrant(isGranted: true, end: { resolved.stopAccessingSecurityScopedResource() })
        }
        if isCatalogFolderActive(folder) { return PendingEditFolderGrant(isGranted: true, end: {}) }
        return .denied
    }
}
