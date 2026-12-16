import SwiftUI
import MapKit
import Photos

/// Photos with a location, on a map. Nearby photos are grouped into one pin with a count.
struct PhotoMapView: View {
    let items: [AssetItem]
    @State private var position: MapCameraPosition = .automatic
    @State private var span: Double = 1
    @State private var opened: Cluster?

    struct Cluster: Identifiable {
        let id: String
        let coordinate: CLLocationCoordinate2D
        let items: [AssetItem]
    }

    private var located: [AssetItem] { items.filter { $0.asset.location != nil } }

    /// Grid-based grouping; the cell size follows the zoom level.
    private var clusters: [Cluster] {
        let cell = max(span / 12, 0.0005)
        var groups: [String: [AssetItem]] = [:]
        for item in located {
            guard let c = item.asset.location?.coordinate else { continue }
            let key = "\(Int((c.latitude / cell).rounded(.down)))_\(Int((c.longitude / cell).rounded(.down)))"
            groups[key, default: []].append(item)
        }
        return groups.map { key, list in
            let lat = list.compactMap { $0.asset.location?.coordinate.latitude }.reduce(0, +) / Double(list.count)
            let lon = list.compactMap { $0.asset.location?.coordinate.longitude }.reduce(0, +) / Double(list.count)
            return Cluster(id: key, coordinate: .init(latitude: lat, longitude: lon), items: list)
        }
    }

    var body: some View {
        Group {
            if located.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "map").font(.largeTitle).foregroundStyle(.secondary)
                    Text(L("No photos with a location yet.")).foregroundStyle(.secondary)
                    Text(L("Allow location for Serene so new photos are tagged."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
            } else {
                Map(position: $position) {
                    ForEach(clusters) { c in
                        Annotation("", coordinate: c.coordinate) {
                            pin(c).onTapGesture { opened = c }
                        }
                    }
                }
                .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
                .onMapCameraChange(frequency: .onEnd) { ctx in
                    span = ctx.region.span.latitudeDelta
                }
            }
        }
        .navigationTitle(L("Map"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $opened) { c in
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                        ForEach(c.items) { item in
                            NavigationLink {
                                ZoomableAsset(asset: item.asset).background(Color.black).ignoresSafeArea()
                            } label: {
                                Color.white.opacity(0.06).aspectRatio(1, contentMode: .fit)
                                    .overlay { AssetImage(asset: item.asset, size: CGSize(width: 360, height: 360), fill: true) }
                                    .clipped()
                            }
                        }
                    }
                }
                .navigationTitle(LF("%d photos", c.items.count))
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func pin(_ c: Cluster) -> some View {
        AssetImage(asset: c.items.last!.asset, size: CGSize(width: 160, height: 160), fill: true)
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white, lineWidth: 2))
            .overlay(alignment: .topTrailing) {
                if c.items.count > 1 {
                    Text("\(c.items.count)")
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Capsule().fill(Color.yellow))
                        .foregroundStyle(.black)
                        .offset(x: 8, y: -8)
                }
            }
            .shadow(radius: 3)
    }
}
