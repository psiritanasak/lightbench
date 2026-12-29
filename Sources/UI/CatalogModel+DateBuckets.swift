import Foundation

extension CatalogModel {
    /// Debounce before a recount. By eye, not measured: it only has to outlast the bursts the camera-data scan publishes in.
    private static let dateBucketDebounce: Duration = .milliseconds(200)

    /// Recounts the date pop-up off the main thread. Cancels a pending or running recount; publishes only when the result changed.
    /// Counts the photos the sidebar selection means (`smartCollectionSourcePhotos`), so the numbers match what choosing one shows
    /// before the other filters narrow it. An active date filter is KEPT when the new scope has no photos in its bucket: the pop-up then
    /// shows it with (0) and Clear removes it.
    func scheduleDateBuckets() {
        dateBucketTask?.cancel()
        dateBucketTask = Task { [weak self] in
            try? await Task.sleep(for: Self.dateBucketDebounce)
            guard !Task.isCancelled, let self else { return }
            let source = smartCollectionSourcePhotos, metadata = metadataByPhotoID
            let work = Task.detached(priority: .utility) {
                DateBuckets.build(photos: source, metadataByPhotoID: metadata, isCancelled: { Task.isCancelled })
            }
            let buckets = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, buckets != dateBuckets else { return }
            dateBuckets = buckets
        }
    }
}
