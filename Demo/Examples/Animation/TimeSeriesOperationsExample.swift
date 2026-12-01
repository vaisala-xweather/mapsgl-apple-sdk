//
//  TimeSeriesOperationsExample.swift
//  Demo
//

import Combine
import CoreLocation
import MapsGLMaps
import SwiftUI

/// Folding a layer's data across the timeline: totals and maximums, overall or per day.
///
/// A source's `operation` draws each interval as the result of folding every interval
/// up to and including it, so scrubbing to time *T* shows the result through *T*.
/// `.sum` adds the intervals together — an hourly precipitation rate becomes a depth —
/// and `.max` keeps each pixel's largest value. A calendar `period` restarts the fold at
/// each UTC day, and `aggregate` shows the day's final result at every one of its
/// intervals; turn `sample.meld` off alongside it so playback steps from one day to the
/// next instead of blending between them.
///
/// The fold runs once a tile holds every interval in the range.
struct TimeSeriesOperationsExample: View {
    private enum Fold: String, CaseIterable, Identifiable {
        case dailyPrecipitation = "Daily precipitation"
        case dailyMaxTemperatures = "Daily max temperatures"
        case maxTemperatures = "Max temperatures"
        case maxWindGusts = "Max wind gusts"
        case maxAirQuality = "Max air quality index"

        var id: Self { self }

        var operation: TimeSeriesOperation {
            switch self {
            case .dailyPrecipitation: TimeSeriesOperation(type: .sum, period: .day, aggregate: true)
            case .dailyMaxTemperatures: TimeSeriesOperation(type: .max, period: .day)
            case .maxTemperatures, .maxWindGusts, .maxAirQuality: TimeSeriesOperation(type: .max)
            }
        }

        var layerCode: WeatherService.LayerCode {
            switch self {
            case .dailyPrecipitation: .precipitation
            case .dailyMaxTemperatures, .maxTemperatures: .temperatures
            case .maxWindGusts: .windGusts
            case .maxAirQuality: .airQualityIndex
            }
        }

        func configuration(service: WeatherService) -> any WeatherLayerConfiguration {
            switch self {
            case .dailyPrecipitation:
                var config = WeatherService.Precipitation(service: service)
                config.source.operation = operation
                // Step from one day's total to the next rather than blending them.
                config.layer.paint.sample.meld = false
                return config
            case .dailyMaxTemperatures, .maxTemperatures:
                var config = WeatherService.Temperatures(service: service)
                config.source.operation = operation
                return config
            case .maxWindGusts:
                var config = WeatherService.WindGusts(service: service)
                config.source.operation = operation
                return config
            case .maxAirQuality:
                var config = WeatherService.AirQualityIndex(service: service)
                config.source.operation = operation
                return config
            }
        }
    }

    @State private var fold: Fold = .dailyPrecipitation
    @State private var position: Double = 0
    @State private var currentDate = Date()
    @State private var startDate = Date()
    @State private var endDate = Date()
    @State private var speed: Double = 1
    @State private var isPlaying = false
    @State private var isPreloadEnabled = false

    var body: some View {
        ExampleMapView(center: CLLocationCoordinate2D(latitude: 30, longitude: -40), zoom: 1) { mapController, subscriptions in
            let timeline = mapController.timeline

            // The next five days. The start is snapped back to the top of the hour so a
            // published frame sits under the playhead from the first draw.
            startDate = Calendar.current.dateInterval(of: .hour, for: Date())?.start ?? Date()
            endDate = startDate.addingTimeInterval(5 * 24 * 60 * 60)
            timeline.startDate = startDate
            timeline.endDate = endDate
            currentDate = timeline.currentDate

            addLayer(fold, to: mapController)
            do {
                try mapController.addWeatherLayer(for: .boundaries)
            } catch {
                print("Failed to add the boundaries layer: \(error)")
            }

            // `goTo(position:)` reports through `onAdvance` too, so the readout follows a
            // scrub as well as playback.
            timeline.onAdvance.publisher
                .receive(on: DispatchQueue.main)
                .sink { [weak timeline] _ in
                    guard let timeline else { return }
                    position = timeline.position
                    currentDate = timeline.currentDate
                }
                .store(in: &subscriptions)

            for signal in [timeline.onPlay, timeline.onResume, timeline.onPause, timeline.onStop] {
                signal.publisher
                    .receive(on: DispatchQueue.main)
                    .sink { [weak timeline] _ in
                        guard let timeline else { return }
                        isPlaying = timeline.isActive && !timeline.isPaused
                    }
                    .store(in: &subscriptions)
            }
        } overlay: { mapController in
            ZStack {
                // The inspector positions its callout in this view's coordinate space,
                // which has to match the map's.
                Color.clear
                    .dataInspectorOverlay(mapControllerProvider: { mapController })
                    .ignoresSafeArea()

                VStack {
                    Spacer()
                    VStack(alignment: .leading, spacing: XWSpace.x2) {
                        ExampleControlGroup(title: "Operation") {
                            Picker("Operation", selection: $fold) {
                                ForEach(Fold.allCases) { fold in
                                    Text(fold.rawValue).tag(fold)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .onChange(of: fold) { [fold] newValue in
                                guard let mapController else { return }
                                mapController.removeWeatherLayer(for: fold.layerCode)
                                addLayer(newValue, to: mapController)
                            }
                        }
                        .padding(.horizontal, XWSpace.x4)

                        timelineControls(for: mapController)
                    }
                    .exampleControlSurface(horizontalPadding: 0)
                }
            }
        }
    }

    private func addLayer(_ fold: Fold, to mapController: DemoMapController) {
        do {
            try mapController.addWeatherLayer(config: fold.configuration(service: mapController.service))
        } catch {
            print("Failed to add \(fold.layerCode.rawValue): \(error)")
        }
    }

    /// The demo's timeline transport, driving the map's timeline.
    ///
    /// The readout is in UTC, the calendar a `period` groups intervals by.
    private func timelineControls(for mapController: DemoMapController?) -> some View {
        TimelineView(
            timelinePosition: Binding {
                position
            } set: { newValue in
                position = newValue
                mapController?.timeline.goTo(position: newValue)
            },
            startDate: Binding {
                startDate
            } set: { newValue in
                startDate = newValue
                mapController?.timeline.startDate = newValue
            },
            endDate: Binding {
                endDate
            } set: { newValue in
                endDate = newValue
                mapController?.timeline.endDate = newValue
            },
            currentDate: $currentDate,
            selectedSpeed: Binding {
                speed
            } set: { newValue in
                speed = newValue
                mapController?.timeline.timeScale = newValue
            },
            isPlaying: Binding {
                isPlaying
            } set: { newValue in
                guard let timeline = mapController?.timeline else { return }
                if !newValue {
                    // Pause rather than stop: stopping rewinds to the start.
                    timeline.pause()
                } else if timeline.isPaused {
                    timeline.resume()
                } else {
                    timeline.play()
                }
            },
            isPreloadEnabled: Binding {
                isPreloadEnabled
            } set: { newValue in
                isPreloadEnabled = newValue
                mapController?.animationOptions.shouldPreloadData = newValue
            },
            timeZone: TimeZone(identifier: "UTC"),
            onScrubbingChanged: { isScrubbing in
                // Hold playback while dragging so the playhead doesn't fight the thumb.
                if isScrubbing {
                    mapController?.timeline.pause()
                }
            }
        )
    }
}

#Preview {
    TimeSeriesOperationsExample()
}
