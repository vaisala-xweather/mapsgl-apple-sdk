//
//  DayNightOverlayExample.swift
//  Demo
//

import CoreLocation
import MapsGLMaps
import SwiftUI

/// Shading the night side of the map, in step with the timeline.
///
/// `addDayNightOverlay(opacity:)` adds the day/night terminator: civil, nautical,
/// astronomical and full-night twilight bands that darken toward night. The bands follow
/// the timeline's current date, so playing or scrubbing it sweeps the terminator across
/// the map. The returned overlay's `opacity` changes it live, and
/// `removeDayNightOverlay()` takes it off.
struct DayNightOverlayExample: View {
    @State private var opacity: Double = 0.8

    var body: some View {
        ExampleMapView(center: CLLocationCoordinate2D(latitude: 30, longitude: -40), zoom: 1) { mapController, _ in
            // A day ahead, so playback sweeps the terminator once around the globe.
            let start = Calendar.current.dateInterval(of: .hour, for: Date())?.start ?? Date()
            mapController.timeline.startDate = start
            mapController.timeline.endDate = start.addingTimeInterval(24 * 3600)

            mapController.addDayNightOverlay(opacity: opacity)
        } overlay: { mapController in
            VStack {
                Spacer()
                VStack(alignment: .leading, spacing: XWSpace.x2) {
                    ExampleControlGroup(title: "Opacity") {
                        Slider(value: $opacity, in: 0...1)
                            .onChange(of: opacity) { value in
                                mapController?.dayNightOverlay?.opacity = value
                            }
                    }
                    .padding(.horizontal, XWSpace.x4)

                    ExampleTimelineBar(mapController: mapController)
                }
                .exampleControlSurface(horizontalPadding: 0)
            }
        }
    }
}

#Preview {
    DayNightOverlayExample()
}
