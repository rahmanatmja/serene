import Photos
import SwiftUI
import UIKit

/// One image manager for the whole gallery, so photos loaded ahead are found again.
enum GalleryImages {
    static let manager = PHCachingImageManager()
    static let screenSize = CGSize(width: 1400, height: 1400)

    static func options(_ version: PHImageRequestOptionsVersion = .current) -> PHImageRequestOptions {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.isNetworkAccessAllowed = true
        o.version = version
        return o
    }

    /// Screen-size versions of the photos next to the one being viewed.
    static func prepare(_ assets: [PHAsset]) {
        manager.stopCachingImagesForAllAssets()
        manager.startCachingImages(for: assets, targetSize: screenSize, contentMode: .aspectFit, options: options())
    }
}

/// The gallery grid. A UICollectionView with fixed sizes: every position is known in advance, so the
/// scroll position can't jump (SwiftUI's lazy grids re-estimate heights while scrolling, and did).
struct PhotoGrid: UIViewRepresentable {
    let days: [GalleryModel.Day]
    let favorites: Set<String>
    let selecting: Bool
    let selected: Set<String>
    let filter: GalleryFilter
    let insets: UIEdgeInsets
    var onTap: (AssetItem) -> Void
    var onHold: (AssetItem) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> GridCollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 2
        layout.minimumInteritemSpacing = 2
        let v = GridCollectionView(frame: .zero, collectionViewLayout: layout)
        v.backgroundColor = .black
        v.indicatorStyle = .white
        v.alwaysBounceVertical = true
        // A tap near the clock (right above the gallery buttons) must not throw you to the oldest photo.
        v.scrollsToTop = false
        v.contentInsetAdjustmentBehavior = .never
        context.coordinator.attach(v)
        return v
    }

    func updateUIView(_ v: GridCollectionView, context: Context) { context.coordinator.update(self, v) }

    final class Coordinator: NSObject, UICollectionViewDelegateFlowLayout {
        private var parent: PhotoGrid
        private var source: UICollectionViewDiffableDataSource<Date, String>!
        private var items: [String: AssetItem] = [:]
        private var titles: [Date: String] = [:]
        private var shape: [String] = []
        private var dates: [String: Date] = [:]
        private var filter: GalleryFilter?

        init(_ p: PhotoGrid) { parent = p }

        func attach(_ v: GridCollectionView) {
            v.delegate = self
            let cell = UICollectionView.CellRegistration<GridCell, String> { [weak self] cell, _, id in
                guard let self, let item = self.items[id] else { return }
                cell.show(item.asset)
                self.mark(cell, id)
            }
            let header = UICollectionView.SupplementaryRegistration<GridHeader>(
                elementKind: UICollectionView.elementKindSectionHeader
            ) { [weak self] view, _, path in
                guard let self, let day = self.source.sectionIdentifier(for: path.section) else { return }
                view.label.text = self.titles[day]
            }
            source = UICollectionViewDiffableDataSource(collectionView: v) { view, path, id in
                view.dequeueConfiguredReusableCell(using: cell, for: path, item: id)
            }
            source.supplementaryViewProvider = { view, _, path in
                view.dequeueConfiguredReusableSupplementary(using: header, for: path)
            }
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(held))
            hold.minimumPressDuration = 0.4
            v.addGestureRecognizer(hold)
        }

        func update(_ p: PhotoGrid, _ v: GridCollectionView) {
            parent = p
            if v.contentInset != p.insets {
                v.contentInset = p.insets
                v.verticalScrollIndicatorInsets = p.insets
                v.setNeedsLayout()
            }
            let newShape = p.days.flatMap { d in ["#\(d.id.timeIntervalSince1970)\(d.title)"] + d.items.map(\.id) }
            var newDates: [String: Date] = [:]
            for d in p.days { for i in d.items { newDates[i.id] = i.asset.modificationDate ?? .distantPast } }

            if newShape != shape || newDates != dates {
                let edited = newDates.filter { dates[$0.key] != nil && dates[$0.key] != $0.value }.map(\.key)
                let first = shape.isEmpty, otherFilter = filter != p.filter
                items = Dictionary(p.days.flatMap(\.items).map { ($0.id, $0) }) { a, _ in a }
                titles = Dictionary(p.days.map { ($0.id, $0.title) }) { a, _ in a }
                shape = newShape
                dates = newDates
                filter = p.filter
                // Opened, filter changed, or already looking at the newest: stay at the newest.
                if first || otherFilter { v.keepAtEnd = true } else if v.isAtEnd && !v.isTracking { v.keepAtEnd = true }
                var snap = NSDiffableDataSourceSnapshot<Date, String>()
                for d in p.days {
                    snap.appendSections([d.id])
                    snap.appendItems(d.items.map(\.id), toSection: d.id)
                }
                if first || otherFilter {
                    source.applySnapshotUsingReloadData(snap)
                } else {
                    snap.reconfigureItems(edited)
                    source.apply(snap, animatingDifferences: false)
                }
                v.setNeedsLayout()
            }
            for path in v.indexPathsForVisibleItems {
                if let c = v.cellForItem(at: path) as? GridCell, let id = source.itemIdentifier(for: path) { mark(c, id) }
            }
        }

        private func mark(_ cell: GridCell, _ id: String) {
            cell.mark(favorite: parent.favorites.contains(id),
                      selected: parent.selecting ? parent.selected.contains(id) : nil)
        }

        // MARK: Exact sizes
        func collectionView(_ v: UICollectionView, layout: UICollectionViewLayout,
                            sizeForItemAt path: IndexPath) -> CGSize {
            let scale = max(v.traitCollection.displayScale, 1)
            let side = max((((v.bounds.width - 4) / 3) * scale).rounded(.down) / scale, 1)
            return CGSize(width: side, height: side)
        }

        func collectionView(_ v: UICollectionView, layout: UICollectionViewLayout,
                            referenceSizeForHeaderInSection section: Int) -> CGSize {
            CGSize(width: v.bounds.width, height: 46)
        }

        // MARK: Touch
        func scrollViewWillBeginDragging(_ v: UIScrollView) { (v as? GridCollectionView)?.keepAtEnd = false }

        func collectionView(_ v: UICollectionView, didSelectItemAt path: IndexPath) {
            v.deselectItem(at: path, animated: false)
            (v as? GridCollectionView)?.keepAtEnd = false
            if let id = source.itemIdentifier(for: path), let item = items[id] { parent.onTap(item) }
        }

        @objc private func held(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began, let v = g.view as? GridCollectionView,
                  let path = v.indexPathForItem(at: g.location(in: v)),
                  let id = source.itemIdentifier(for: path), let item = items[id] else { return }
            v.keepAtEnd = false
            parent.onHold(item)
        }
    }
}

final class GridCollectionView: UICollectionView {
    /// Stay at the newest photo until the first touch.
    var keepAtEnd = true
    private var lastWidth: CGFloat = 0

    private var endOffset: CGFloat {
        max(collectionViewLayout.collectionViewContentSize.height + contentInset.bottom - bounds.height, -contentInset.top)
    }
    var isAtEnd: Bool { contentOffset.y >= endOffset - 40 }

    override func layoutSubviews() {
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            collectionViewLayout.invalidateLayout()
        }
        super.layoutSubviews()
        // Before anything is drawn, so the oldest photos never flash by.
        if keepAtEnd, bounds.height > 0, numberOfSections > 0, abs(contentOffset.y - endOffset) > 0.5 {
            contentOffset.y = endOffset
            super.layoutSubviews()
        }
    }
}

final class GridHeader: UICollectionReusableView {
    let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .white
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = CGRect(x: 12, y: 18, width: bounds.width - 24, height: 20)
    }
}

final class GridCell: UICollectionViewCell {
    private let photo = UIImageView()
    private let heart = GridCell.icon("heart.fill", 10)
    private let live = GridCell.icon("livephoto", 11)
    private let length = UILabel()
    private let shade = UIView()
    private let check = UIImageView()
    private var assetID: String?
    private var version: Date?
    private var request: PHImageRequestID?

    private static func icon(_ name: String, _ size: CGFloat) -> UIImageView {
        let v = UIImageView(image: UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)))
        v.tintColor = .white
        v.contentMode = .center
        v.layer.shadowOpacity = 0.5
        v.layer.shadowRadius = 2
        v.layer.shadowOffset = .zero
        return v
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor(white: 1, alpha: 0.06)
        contentView.clipsToBounds = true
        photo.contentMode = .scaleAspectFill
        photo.clipsToBounds = true
        length.font = .systemFont(ofSize: 10, weight: .semibold)
        length.textColor = .white
        length.textAlignment = .right
        length.layer.shadowOpacity = 0.6
        length.layer.shadowRadius = 2
        length.layer.shadowOffset = .zero
        shade.backgroundColor = UIColor(white: 0, alpha: 0.3)
        check.contentMode = .scaleAspectFit
        for v in [photo, shade, heart, live, length, check] as [UIView] { contentView.addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = contentView.bounds
        photo.frame = b
        shade.frame = b
        live.frame = CGRect(x: 3, y: 3, width: 20, height: 20)
        heart.frame = CGRect(x: 3, y: b.height - 22, width: 20, height: 20)
        length.frame = CGRect(x: 26, y: b.height - 20, width: b.width - 31, height: 16)
        check.frame = CGRect(x: b.width - 30, y: 6, width: 24, height: 24)
    }

    func show(_ asset: PHAsset) {
        live.isHidden = !asset.mediaSubtypes.contains(.photoLive)
        length.isHidden = asset.mediaType != .video
        if asset.mediaType == .video {
            let s = Int(asset.duration.rounded())
            length.text = String(format: "▶ %d:%02d", s / 60, s % 60)
        }
        guard asset.localIdentifier != assetID || asset.modificationDate != version else { return }
        if let request { GalleryImages.manager.cancelImageRequest(request) }
        if asset.localIdentifier != assetID { photo.image = nil }
        let id = asset.localIdentifier
        assetID = id
        version = asset.modificationDate
        request = GalleryImages.manager.requestImage(
            for: asset, targetSize: CGSize(width: 400, height: 400), contentMode: .aspectFill,
            options: GalleryImages.options()
        ) { [weak self] img, _ in
            guard let self, self.assetID == id, let img else { return }
            self.photo.image = img
        }
    }

    /// `selected` is nil when not selecting.
    func mark(favorite: Bool, selected: Bool?) {
        heart.isHidden = !favorite
        shade.isHidden = selected != true
        check.isHidden = selected == nil
        if let selected {
            check.image = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle")
            check.tintColor = selected ? .systemYellow : .white
        }
    }
}
