//
//  ExampleTimelineBar.swift
//  Demo
//

import Combine
import MapsGLMaps
import SwiftUI

/// The demo's timeline transport (``TimelineView``), wired to a map's timeline.
///
/// Drop it into an example's overlay to play and scrub the map. It follows the
/// timeline on its own, so the example needs no timeline wiring of its own.
struct ExampleTimelineBar: View {
    let mapController: DemoMapController?

    /// The zone the readout is shown in. `nil` shows the device's own zone.
    var timeZone: TimeZone? = nil

    @StateObject private var model = ExampleTimelineModel()

    var body: some View {
        // Shown once the controller exists, so `onAppear` attaches to it.
        if let mapController {
            timelineView
                .onAppear { model.attach(to: mapController) }
        }
    }

    private var timelineView: some View {
        TimelineView(
            timelinePosition: Binding { model.position } set: { model.goTo(position: $0) },
            startDate: Binding { model.startDate } set: { model.timeline?.startDate = $0 },
            endDate: Binding { model.endDate } set: { model.timeline?.endDate = $0 },
            currentDate: Binding { model.currentDate } set: { _ in },
            selectedSpeed: $model.speed,
            isPlaying: Binding { model.isPlaying } set: { model.setPlaying($0) },
            isPreloadEnabled: $model.isPreloadEnabled,
            timeZone: timeZone,
            onScrubbingChanged: { isScrubbing in
                // Hold playback while dragging so the playhead doesn't fight the thumb.
                if isScrubbing {
                    model.timeline?.pause()
                }
            }
        )
    }
}

/// Mirrors a map's timeline for ``ExampleTimelineBar``.
@MainActor
private final class ExampleTimelineModel: ObservableObject {
    @Published private(set) var position: Double = 0
    @Published private(set) var currentDate = Date()
    @Published private(set) var startDate = Date()
    @Published private(set) var endDate = Date()
    @Published private(set) var isPlaying = false

    @Published var speed: Double = 1 {
        didSet { timeline?.timeScale = speed }
    }

    @Published var isPreloadEnabled = false {
        didSet { mapController?.animationOptions.shouldPreloadData = isPreloadEnabled }
    }

    private weak var mapController: DemoMapController?
    private var subscriptions: Set<AnyCancellable> = []

    var timeline: Timeline? { mapController?.timeline }

    func attach(to mapController: DemoMapController) {
        guard mapController !== self.mapController else { return }
        self.mapController = mapController
        subscriptions = []

        let timeline = mapController.timeline
        speed = timeline.timeScale
        isPreloadEnabled = mapController.animationOptions.shouldPreloadData
        sync(from: timeline)

        // `goTo(position:)` reports through `onAdvance` too, so the readout follows a
        // scrub as well as playback.
        let events: [AnyPublisher<Void, Never>] = [
            timeline.onAdvance.publisher.map { _ in }.eraseToAnyPublisher(),
            timeline.onRangeChange.publisher.map { _ in }.eraseToAnyPublisher(),
            timeline.onPlay.publisher,
            timeline.onPause.publisher,
            timeline.onResume.publisher,
            timeline.onStop.publisher,
        ]
        Publishers.MergeMany(events)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak timeline] in
                guard let self, let timeline else { return }
                self.sync(from: timeline)
            }
            .store(in: &subscriptions)
    }

    func goTo(position: Double) {
        self.position = position
        timeline?.goTo(position: position)
    }

    func setPlaying(_ isPlaying: Bool) {
        guard let timeline else { return }
        if !isPlaying {
            // Pause rather than stop: stopping rewinds to the start.
            timeline.pause()
        } else if timeline.isPaused {
            timeline.resume()
        } else {
            timeline.play()
        }
    }

    private func sync(from timeline: Timeline) {
        position = timeline.position
        currentDate = timeline.currentDate
        startDate = timeline.startDate
        endDate = timeline.endDate
        isPlaying = timeline.isAnimating
    }
}
