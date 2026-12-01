//
//  LayerOrderingExample.swift
//  Demo
//

import Combine
import CoreLocation
import MapsGLMaps
import SwiftUI

/// Controlling where weather layers stack, by ordering slot rather than by style layer id.
///
/// Each weather layer lands in a slot for its kind, and layers sharing a slot are
/// ordered by stack rank. Temperatures and radar land in `.underlay` — radar above
/// temperatures, both below the basemap's admin boundaries. Wind particles and alert
/// outlines both sit in `.inlay`, particles below the alert lines.
///
/// Slots move as a unit and layers move between them, so neither needs a lookup of the
/// basemap's own layers:
///
/// - `setSlotBeforeId(_:_:)` pins a slot's ceiling below a named basemap layer — here,
///   the `.underlay` band under the basemap's roads, so highways draw over the weather.
///   `nil` restores the default.
/// - `moveLayerToSlot(id:slot:stackRank:)` moves one layer into another slot — here,
///   radar into `.inlay`, so it stacks with the vector marks instead of other fills.
struct LayerOrderingExample: View {
    @State private var roadsOverWeather = false
    @State private var radarInInlay = false

    /// The basemap's bottom-most road layer. Road layers are named differently between
    /// styles — `tunnel-`/`road-`/`bridge-` on Mapbox, `tunnel_`/`highway_`/`bridge_` on
    /// OpenMapTiles styles — but share these prefixes.
    @State private var roadLayerId: String?

    /// The id the radar layer was added under.
    @State private var radarLayerId: String?

    var body: some View {
        // Close enough for the basemap to draw its highways, which start around zoom 5.
        ExampleMapView(center: CLLocationCoordinate2D(latitude: 40, longitude: -85.5), zoom: 5.5) { mapController, subscriptions in
            for code in [WeatherService.LayerCode.temperatures, .radar, .windParticles, .alertsOutline] {
                do {
                    try mapController.addWeatherLayer(for: code)
                } catch {
                    print("Failed to add \(code.rawValue): \(error)")
                }
            }

            radarLayerId = mapController.weatherLayer(for: .radar)?.id
            roadLayerId = mapController.styleLayerOrder().first { id in
                ["tunnel", "road", "bridge", "highway"].contains { id.hasPrefix($0) }
            }
        } overlay: { mapController in
            ExampleControlPanel {
                ExampleControlGroup(title: "Layer ordering") {
                    Toggle("Draw roads over the weather", isOn: $roadsOverWeather)
                        .disabled(roadLayerId == nil)
                        .onChange(of: roadsOverWeather) { isOn in
                            mapController?.setSlotBeforeId(.underlay, isOn ? roadLayerId : nil)
                        }

                    Toggle("Move radar into the inlay slot", isOn: $radarInInlay)
                        .disabled(radarLayerId == nil)
                        .onChange(of: radarInInlay) { isOn in
                            guard let mapController, let radarLayerId else { return }
                            do {
                                try mapController.moveLayerToSlot(id: radarLayerId, slot: isOn ? .inlay : .underlay)
                            } catch {
                                print("Failed to move the radar layer: \(error)")
                            }
                        }
                }
                .font(.subheadline)

                Text("Default: underlay below admin boundaries, radar above temperatures; particles and alerts share inlay.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

#Preview {
    LayerOrderingExample()
}
