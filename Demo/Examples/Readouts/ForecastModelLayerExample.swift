//
//  ForecastModelLayerExample.swift
//  Demo
//

import Combine
import CoreLocation
import MapsGLMaps
import SwiftUI

/// Showing one or more forecast models' temperatures over the United States.
///
/// Each forecast model publishes its own version of the built-in layers, under codes
/// such as `.gfsTemperatures` and `.nbmConusTemperatures`, and
/// `service.modelLayer(_:)` builds the configuration for one: the base layer's paint,
/// legend and inspector formatting, drawn from the model's own source. GFS, ECMWF HRES
/// and GEFS are global; NBM CONUS and NDFD CONUS are clipped to their native grids, so
/// turning one on alongside a global model shows where its coverage ends.
///
/// Every model's fill uses the same temperature color scale, so with more than one
/// visible the opacity drops to let overlapping coverage show through. The data
/// inspector labels a lone model's row with its family — **Temperature (GFS)** — and
/// merges several models into one **Temperature** row with a column per model.
struct ForecastModelLayerExample: View {
    private enum Model: String, CaseIterable, Identifiable {
        case gfs = "GFS"
        case ecmwfHres = "ECMWF HRES"
        case gefs = "GEFS"
        case nbmConus = "NBM CONUS"
        case ndfdConus = "NDFD CONUS"

        var id: Self { self }

        var layerCode: WeatherService.LayerCode {
            switch self {
            case .gfs: .gfsTemperatures
            case .ecmwfHres: .ecmwfHresTemperatures
            case .gefs: .gefsTemperatures
            case .nbmConus: .nbmConusTemperatures
            case .ndfdConus: .ndfdConusTemperatures
            }
        }
    }

    @State private var enabledModels = Set(Model.allCases)

    /// The opacity the model layers currently on the map were built with.
    @State private var appliedOpacity: Float = 1

    var body: some View {
        ExampleMapView(center: CLLocationCoordinate2D(latitude: 39, longitude: -98)) { mapController, subscriptions in
            // Now through two days out, so the range is covered by every model's
            // forecast. The start is snapped back to the top of the hour so a published
            // frame sits under the playhead from the first draw.
            let now = Calendar.current.dateInterval(of: .hour, for: Date())?.start ?? Date()
            mapController.timeline.startDate = now
            mapController.timeline.endDate = now.addingTimeInterval(2 * 24 * 60 * 60)

            syncModels(on: mapController)
        } overlay: { mapController in
            ZStack {
                // The inspector positions its callout in this view's coordinate space,
                // which has to match the map's.
                Color.clear
                    .dataInspectorOverlay(mapControllerProvider: { mapController })
                    .ignoresSafeArea()

                VStack(alignment: .trailing, spacing: 8) {
                    Spacer()

                    LegendControlView(mapControllerProvider: { mapController })
                        .exampleLegendFrame()

                    ExampleControlGroup(title: "Forecast temperatures") {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: XWSpace.x2), count: 3), spacing: XWSpace.x2) {
                            ForEach(Model.allCases) { model in
                                let isOn = enabledModels.contains(model)
                                Button {
                                    setModel(model, enabled: !isOn, mapController: mapController)
                                } label: {
                                    Text(model.rawValue)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .buttonStyle(XWChipButtonStyle(isSelected: isOn))
                                .accessibilityAddTraits(isOn ? .isSelected : [])
                            }
                        }
                    }
                    .exampleControlSurface()
                }
            }
        }
    }

    private func setModel(_ model: Model, enabled: Bool, mapController: DemoMapController?) {
        if enabled {
            enabledModels.insert(model)
        } else {
            enabledModels.remove(model)
        }
        if let mapController {
            syncModels(on: mapController)
        }
    }

    /// Adds the checked models, removes the unchecked ones, and rebuilds any that stay
    /// on when the shared opacity changes.
    private func syncModels(on mapController: DemoMapController) {
        let opacity: Float = enabledModels.count > 1 ? 0.55 : 1
        // Paint is captured when a layer is built, so a new opacity means re-adding.
        let opacityChanged = opacity != appliedOpacity

        for model in Model.allCases {
            let code = model.layerCode
            let isOnMap = mapController.hasWeatherLayer(for: code)
            let isWanted = enabledModels.contains(model)

            if isOnMap && (!isWanted || opacityChanged) {
                mapController.removeWeatherLayer(for: code)
            }

            guard isWanted && (!isOnMap || opacityChanged),
                  let config = mapController.service.modelLayer(code) else {
                continue
            }

            do {
                try mapController.addWeatherLayer(config: Self.applying(opacity: opacity, to: config))
            } catch {
                print("Failed to add \(code.rawValue): \(error)")
            }
        }

        appliedOpacity = opacity
    }

    /// `config` with its layer drawn at `opacity`.
    ///
    /// Generic so the layer's own descriptor type — and so its paint's — is known when
    /// the opacity is written.
    private static func applying<Configuration: WeatherLayerConfiguration>(
        opacity: Float,
        to config: Configuration
    ) -> Configuration {
        var config = config
        config.layer.paint.opacity = Opacity(value: opacity)
        return config
    }
}

#Preview {
    ForecastModelLayerExample()
}
