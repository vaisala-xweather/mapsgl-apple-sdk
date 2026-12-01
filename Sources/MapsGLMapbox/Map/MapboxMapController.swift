//
//  MapboxMapController.swift
//  MapsGL Prototype
//
//  Created by Slipp Douglas Thompson on 9/26/23.
//

import Spatial
import OSLog
import Combine
import CoreLocation
import UIKit
import MapsGLCore
import MapsGLMaps
@_spi(Experimental) import MapboxMaps // SPI Experimental req'd for `MapboxMaps.CustomLayer`

/// A strategy protocol for deciding **where** a Mapbox style layer should be inserted.
///
/// Conformers can choose a slot (e.g. `.bottom`, `.middle`, `.top`) or a relative
/// position (e.g. `.below("building")`) by returning a ``MapboxMapController/Placement``.
/// Implementations may examine both the layer and the current map style.
public protocol MapboxLayerPlacementProviding {
	func placement(for layer: MapboxMaps.Layer, on map: MapboxMaps.MapboxMap) -> MapboxMapController.Placement
}

/// A map controller implementation using the MapboxMaps SDK.
///
/// `MapboxMapController` integrates MapsGL rendering layers with a `MapboxMaps.MapboxMap`
/// and provides lifecycle management for adding, removing, and reordering custom layers.
///
/// It supports custom renderer integration through `MapboxLayerHost` and
/// `MapboxMaps.CustomLayer`, allowing MapsGL-compatible content to be rendered
/// atop a Mapbox-based map.
///
/// The controller ensures proper layer synchronization and defers operations
/// until the style is fully loaded to avoid premature access errors.
public final class MapboxMapController : MapController<MapboxMaps.MapboxMap> {
	private var isStyleLoaded: Bool = false
	private var mapboxCancellables: Set<AnyCancellable> = []
	
	/// Creates a `MapboxMapController` from a `MapboxMaps.MapView`.
	/// - Parameters:
	///   - map: The map view instance.
	///   - account: The associated Xweather account.
	///   - slotOptions: Configuration for the layer-ordering slots. See
	///     ``MapController/init(map:window:account:slotOptions:)``.
	public convenience init(
		map: MapboxMaps.MapView,
		account: XweatherAccount,
		slotOptions: SlotRegistryOptions = SlotRegistryOptions()
	) {
		self.init(map: map.mapboxMap, window: map.window, account: account, slotOptions: slotOptions)
	}
	
	/// Initializes the map controller with a Mapbox map, optional window, and account.
	/// - Parameters:
	///   - map: The underlying Mapbox map instance.
	///   - window: An optional window for context.
	///   - account: The associated Xweather account.
	///   - slotOptions: Configuration for the layer-ordering slots. See
	///     ``MapController/init(map:window:account:slotOptions:)``.
	public override init(
		map: MapboxMaps.MapboxMap,
		window: UIWindow? = nil,
		account: XweatherAccount,
		slotOptions: SlotRegistryOptions = SlotRegistryOptions()
	) {
		super.init(map: map, window: window, account: account, slotOptions: slotOptions)
		
		self.map.onStyleLoaded.observe { [weak self] loaded in
			Task { @MainActor [weak self] in
				self?.updateManagedLayersForStyle()
			}
		}.store(in: &mapboxCancellables)
		
		self.map.onCameraChanged.observe { [weak self] _ in
			self?.forwardMapMove()
		}.store(in: &mapboxCancellables)
		
		self.map.onMapIdle.observe { [weak self] _ in
			self?.forwardMapMoveEnd()
		}
		.store(in: &mapboxCancellables)
		
		// Interactions
		self.map.addInteraction(TapInteraction { [weak self] context in
			self?.forwardMapTap(to: context.point, coordinate: context.coordinate)
			return false
		})
		
		self.isStyleLoaded = self.map.isStyleLoaded
		initialize()
	}
	
	// MARK: Coordinate Conversions
	
	override public func point(for coordinate: CLLocationCoordinate2D) -> CGPoint {
		return map.point(for: coordinate)
	}
	
	override public func coordinate(for point: CGPoint) -> CLLocationCoordinate2D {
		return map.coordinate(for: point)
	}
	
	// MARK: MapController
	
	/// Performs controller setup once the style is ready.
	///
	/// This calls `super.initialize()` within `doEnsuringStyleLoaded` to ensure that
	/// style-dependent work is deferred until the style has finished loading.
	public override func initialize() {		
		doEnsuringStyleLoaded { [weak self] in
			guard let self else { return }
			self.superInit()
		}
	}
	
	@MainActor
	private func superInit() {
		// The fences have to be on the style before the first add resolves an anchor against
		// them.
		materializeSlotSentinels()
		// Pulled into a local function due to:
		// 'Using 'super' in a closure where 'self' is explicitly captured is not yet supported'
		super.initialize()
	}
	
	/// Moves a map layer beneath another layer by ID.
	/// - Parameters:
	///   - id: The id of the layer to move.
	///   - beforeId: If non-nil, the destination layer id to move **below**; otherwise `.default` is used.
	/// - Throws: Errors thrown by Mapbox style mutation.
	override public func moveLayer(id: String, beforeId: String?) throws {
		try super.moveLayer(id: id, beforeId: beforeId)
		let beforeId = hostBeforeId(forMovingLayerId: id, beforeId: beforeId)
		guard map.layerExists(withId: id) else { return }

		// MapsGL Metal layers are bridged as persistent Mapbox `CustomLayer`s. Mapbox's
		// `moveLayer` on a persistent custom layer leaves the persistent custom-layer
		// registry in a state that breaks a later re-add of another such layer (a
		// removed-then-re-enabled data-query text layer fails to re-appear). Reposition
		// these the same way they were first inserted — remove and re-add through the
		// bridge — which is a clean insert and preserves the caller's placement (and
		// slot, in slotted styles).
		if let layer = getLayer(id: id), layer is any MapsGLMetalLayer {
			removeFromMap(layer: layer)
			addToMap(layer: layer, beforeId: beforeId) { [weak self] in
				self?.invalidateLayerOrder()
			}
			return
		}

		if let beforeId {
			try map.moveLayer(withId: id, to: .below(beforeId))
		} else {
			try map.moveLayer(withId: id, to: .default)
		}
		invalidateLayerOrder()
	}

	/// The Mapbox style's layer identifiers in draw order, bottom-most first, excluding
	/// MapsGL's own slot sentinels — they mark slot ceilings and draw nothing, so nothing that
	/// reasons about draw order should see them.
	public override func styleLayerOrder() -> [String] {
		map.allLayerIdentifiers.map(\.id).filter { !SlotId.isSentinelStyleLayerId($0) }
	}

	// MARK: Adding/Removing MapsGL Resources
	
	/// MapsGL sources are read by MapsGL's own renderers, never by the Mapbox
	/// style, so there is nothing to bridge. Reports completion so callers
	/// awaiting a source add still proceed.
	public override func addToMap(source: some DataSource, onSourceAdded: (() -> Void)? = nil) {
		doEnsuringStyleLoaded { onSourceAdded?() }
	}
	
	/// Adds a MapsGL layer to the Mapbox style, converting it to the appropriate Mapbox layer.
	/// - Parameters:
	///   - layer: The MapsGL layer.
	///   - beforeId: Optional id to place the layer **below**.
	public override func addToMap(layer: any MapsGLLayer, beforeId: String?, onLayerAdded: (() -> Void)? = nil) {
		doEnsuringStyleLoaded { [weak self] in
			guard let self = self else { return }
			guard !self.map.layerExists(withId: layer.id) else { return }
			let handleLayerAdded = { [weak self] in
				onLayerAdded?()
			}
			do {
				if let metalLayer = layer as? any MapsGLMetalLayer {
					try addMapsGLMetalLayer(layer: metalLayer, beforeId: beforeId) {
						handleLayerAdded()
					}
				}
			} catch {
				Logger.map.fault("Failed to add layer to map: \(error)")
			}
		}
	}
	
	/// No-op counterpart to ``addToMap(source:onSourceAdded:)`` — MapsGL sources
	/// are never added to the Mapbox style.
	public override func removeFromMap(source: any DataSource) {}
	
	/// Removes a previously added layer from the style and from the controller’s registry.
	/// - Parameter layer: The layer to remove.
	public override func removeFromMap(layer: any MapsGLLayer) {
		doEnsuringStyleLoaded { [weak self] in
			guard let self = self else { return }
			do {
				// Remove the `MapboxMaps.CustomLayer` from the `MapboxMaps.MapboxMap`.
				if self.map.layerExists(withId: layer.id) {
					try self.map.removeLayer(withId: layer.id)
				}
				placementByLayerId.removeValue(forKey: layer.id)
				
				// Remove the `MapboxLayerHost` from the superclass `MapController`.
				try removeLayerHost(id: layer.id)
			} catch {
				Logger.map.fault("Failed to remove layer from map: \(error)")
			}
		}
	}
	
	/// Requests a style repaint on the underlying Mapbox map.
	public override func didRequestRedraw() {
		map.triggerRepaint()
	}
	
	/// Syncs mask and managed layers with the current style, re-applying cached placements as needed.
	///
	/// The new style brings its own layers and none of MapsGL's sentinels, so the fences are
	/// rebuilt and repositioned first — a cached placement naming one then resolves against a
	/// fence that is already where the new style's ceiling puts it.
	@MainActor
	private func updateManagedLayersForStyle() {
		materializeSlotSentinels()
		placementByLayerId.keys.forEach { id in
			guard self.map.layerExists(withId: id) else { return }
			do {
				guard let placement = placementByLayerId[id] else { return }
				let layer = try self.map.layer(withId: id)
				try PlacementResolver.apply(placement, to: layer, in: self)
			} catch {
				Logger.map.error("Failed to update placement for layer `\(id)`: \(error.localizedDescription)")
			}
		}
		// A cached placement is the anchor resolved against the *previous* style — right for a
		// layer anchored to a fence or to a MapsGL sibling, stale for one placed before any
		// style had loaded, and resolved against a different ceiling for `underlay`. Re-anchor
		// the slotted layers from their slots; the pins above stand for everything else.
		try? reprojectSlots()
		// A new style brings its own layers, and the re-applied placements above move
		// MapsGL's within them.
		invalidateLayerOrder()
	}
	
	// MARK: Layer Ordering Slots
	
	/// Materializes the per-slot sentinel layers and positions them, then re-anchors every
	/// slotted layer against the fences that moved.
	///
	/// Repositioning a sentinel does not carry the layers that were inserted below it, so a
	/// fence move is always followed by a reprojection.
	public override func slotsDidChange() {
		guard !isProjectingSlots else { return }
		materializeSlotSentinels()
		super.slotsDidChange()
	}
	
	/// The host anchor for a layer at `rank` within `slot`, resolved against the loaded style.
	///
	/// Precedence: the lowest-ranked same-slot sibling above it that the style holds; this
	/// slot's own fence; the slot's ceiling, when the style holds it; the fence of the nearest
	/// slot above; otherwise the top of the style.
	///
	/// A layer in a higher slot is never a candidate — anchoring to one would lift this layer
	/// over its own slot's ceiling. The fences exist so a lower slot has something stable to
	/// hang from instead.
	public override func resolveHostAnchor(forLayerId id: String, slot: SlotId, rank: Int) -> String? {
		if let siblingId = siblingOnStyle(in: slot, above: rank, excluding: id) {
			return siblingId
		}
		
		let sentinelId = slot.sentinelStyleLayerId
		if map.layerExists(withId: sentinelId) {
			return sentinelId
		}
		
		if let ceilingId = getSlotHostBeforeId(slot), map.layerExists(withId: ceilingId) {
			return ceilingId
		}
		
		return firstSentinelOnStyle(above: slot)
	}
	
	/// The slot's configured ceiling, falling back for ``SlotId/underlay`` to the loaded
	/// style's bottom-most admin boundary — which is what puts weather layers under the
	/// basemap's borders without the caller naming a layer.
	public override func getSlotHostBeforeId(_ id: SlotId) -> String? {
		if let configuredId = super.getSlotHostBeforeId(id) {
			return configuredId
		}
		guard id == .underlay else { return nil }
		return map.bottomMostAdminBoundaryLayerId()
	}
	
	/// The lowest-ranked layer in `slot` ranked above `rank` that the style actually holds.
	/// A slotted layer whose style layer is absent — added before the style loaded, or dropped
	/// by a style change — is skipped rather than anchored to.
	@MainActor
	private func siblingOnStyle(in slot: SlotId, above rank: Int, excluding id: String) -> String? {
		slotSiblingIds(above: id, in: slot, rank: rank).first { map.layerExists(withId: $0) }
	}
	
	/// The sentinel of the nearest slot above `slot` that the style holds.
	@MainActor
	private func firstSentinelOnStyle(above slot: SlotId) -> String? {
		let order = listSlots().map(\.id)
		guard let index = order.firstIndex(of: slot) else { return nil }
		return order[(index + 1)...]
			.map(\.sentinelStyleLayerId)
			.first { map.layerExists(withId: $0) }
	}
	
	/// Adds any missing slot sentinel to the style, then positions them all.
	///
	/// A sentinel is a hidden background layer marking one slot's ceiling. Layers are anchored
	/// below their own slot's sentinel, so adding one layer never has to re-insert the others,
	/// and the id is stable across style changes — which is what lets a cached placement
	/// survive one.
	@MainActor
	private func materializeSlotSentinels() {
		guard map.isStyleLoaded else { return }
		
		for slotId in listSlots().map(\.id) {
			let sentinelId = slotId.sentinelStyleLayerId
			guard !map.layerExists(withId: sentinelId) else { continue }
			var sentinel = MapboxMaps.BackgroundLayer(id: sentinelId)
			sentinel.visibility = .constant(.none)
			sentinel.backgroundOpacity = .constant(0)
			do {
				try map.addPersistentLayer(sentinel, layerPosition: .default)
			} catch {
				Logger.map.error("Failed to add slot sentinel `\(sentinelId)`: \(error.localizedDescription)")
			}
		}
		
		positionSlotSentinels()
	}
	
	/// Moves each sentinel to its slot's ceiling and applies the slot's Mapbox Standard band.
	///
	/// Walks the slots top → bottom so a lower slot's fence can hang from one already in
	/// place: a slot with no ceiling of its own sits directly below the fence above it.
	@MainActor
	private func positionSlotSentinels() {
		guard map.isStyleLoaded else { return }
		
		for slotId in listSlots().map(\.id).reversed() {
			let sentinelId = slotId.sentinelStyleLayerId
			guard map.layerExists(withId: sentinelId) else { continue }
			do {
				try map.moveLayer(withId: sentinelId, to: sentinelPosition(for: slotId))
				let standardSlot = mapboxStandardSlot(for: slotId)
				try map.updateLayer(withId: sentinelId, type: MapboxMaps.BackgroundLayer.self) { layer in
					layer.slot = standardSlot
				}
			} catch {
				Logger.map.error("Failed to position slot sentinel `\(sentinelId)`: \(error.localizedDescription)")
			}
		}
	}
	
	/// Where a slot's sentinel belongs: below the slot's ceiling when the style holds one,
	/// otherwise below the fence of the nearest slot above, otherwise at the top of the style.
	@MainActor
	private func sentinelPosition(for slotId: SlotId) -> MapboxMaps.LayerPosition {
		if let ceilingId = getSlotHostBeforeId(slotId), map.layerExists(withId: ceilingId) {
			return .below(ceilingId)
		}
		if let aboveId = firstSentinelOnStyle(above: slotId) {
			return .below(aboveId)
		}
		return .default
	}
	
	/// The Mapbox Standard band a slot's layers belong to, or `nil` when the loaded style
	/// advertises no slots — which is every classic style.
	///
	/// `underlay` maps to `middle` (above the basemap's polygons and lines, below its labels);
	/// every other slot maps to `top`. A slot definition's own
	/// ``SlotDefinition/mapboxStandardSlot`` overrides that.
	@MainActor
	private func mapboxStandardSlot(for slotId: SlotId) -> MapboxMaps.Slot? {
		let requested = listSlots().first { $0.id == slotId }?.mapboxStandardSlot
			?? (slotId == .underlay ? .middle : .top)
		guard let slot = MapboxMaps.Slot(rawValue: requested.rawValue),
			map.allSlotIdentifiers.contains(slot)
		else { return nil }
		return slot
	}
	
	// MARK: MapsGL Layer Bridge
	
	/// Bridges a `MapsGLMetalLayer` into a `MapboxMaps.CustomLayer` and inserts it with resolved placement.
	private func addMapsGLMetalLayer(layer: some MapsGLMetalLayer, beforeId: String?, onLayerAdded: (() -> Void)? = nil) throws {
		guard !containsLayerHost(forId: layer.id) else { return }
		
		// Create the `MapboxLayerHost` (with the `MapsGLLayer`), and add to the superclass `MapController`.
		let layerHost = try MapboxLayerHost(map: self.map, layer: layer)
		try addLayerHost(layerHost)
		
		var mapboxCustomLayer = MapboxMaps.CustomLayer(id: layer.id, renderer: layerHost, slot: nil)
		let placement = PlacementResolver.make(for: mapboxCustomLayer, in: self, provider: placementProvider, beforeId: beforeId)
		let resolvedPlacement = placement.resolved(for: self.map)
		mapboxCustomLayer.slot = resolvedPlacement.slot
		try self.map.addPersistentLayer(mapboxCustomLayer, layerPosition: resolvedPlacement.position)
		placementByLayerId[mapboxCustomLayer.id] = resolvedPlacement
		onLayerAdded?()
	}
	
	// MARK: Layer Placement
	
	private var placementByLayerId: [String: Placement] = [:]
	
	/// Describes the desired **placement** of a Mapbox style layer.
	///
	/// Placement is the combination of:
	/// - ``position``: a `LayerPosition` such as `.default`, `.below(id)`, `.above(id)`; and
	/// - ``slot``: an optional `Slot` used by styles that define slot regions.
	public struct Placement {
		/// A relative position in the layer stack (default/above/below).
		public var position: MapboxMaps.LayerPosition
		/// The target slot (if the active style supports slots).
		public var slot: MapboxMaps.Slot?
		
		/// Creates a placement with an optional slot and a position (defaults to `.default`).
		/// - Parameters:
		///   - position: Where the layer should be inserted relative to others.
		///   - slot: A style slot to target, if available in the current style.
		public init(position: MapboxMaps.LayerPosition = .default, slot: MapboxMaps.Slot? = nil) {
			self.position = position
			self.slot = slot
		}
		
		/// Resolves this placement against the current style, returning an adjusted copy.
		///
		/// Resolution rules:
		/// - If ``position`` is `.above(id)` or `.below(id)` and the referenced `id` exists,
		///   the resulting slot is coerced to match that layer’s slot (for slotted styles).
		/// - If the referenced `id` does **not** exist, the position falls back to `.default`.
		/// - If ``slot`` is non-nil but the active style does not define that slot
		///   (see `MapboxMap.allSlotIdentifiers`), the slot is cleared to `nil`.
		///
		/// - Parameter map: The map whose current style is used for resolution.
		/// - Returns: A copy of `Placement` that is valid for the active style.
		public func resolved(for map: MapboxMaps.MapboxMap) -> Placement {
			var resolved = self
			
			switch resolved.position {
			case .above(let id):
				fallthrough
			case .below(let id):
				// For Mapbox styles that contain slots, layers inserted relative to another layer need to be 
				// added to the same slot. So get the slot for the associated layer if it exists and use it instead.
				if map.layerExists(withId: id) {
					do {
						let layer = try map.layer(withId: id)
						resolved.slot = layer.slot
					} catch {
						Logger.map.error("Failed to retrieve layer slot for `\(id)`: \(error)")
					}
				} else {
					resolved.position = .default
				}
			default: break
			}
			
			// If the style does not advertise the chosen slot, ignore it to avoid errors.
			if let slot = resolved.slot, map.allSlotIdentifiers.contains(slot) == false {
				resolved.slot = nil
			}
			
			return resolved
		}
	}
	
	/// A convenience implementation that wraps a closure for computing placement. Useful for quick customization 
	/// without defining a separate type.
	public struct PlacementProvider: MapboxLayerPlacementProviding {
		public typealias Resolver = (_ layer: MapboxMaps.Layer, _ map: MapboxMaps.MapboxMap) -> Placement
		private let resolver: Resolver
		
		public init(_ resolver: @escaping Resolver) { self.resolver = resolver }
		
		public func placement(for layer: MapboxMaps.Layer, on map: MapboxMaps.MapboxMap) -> Placement {
			resolver(layer, map)
		}
	}
	
	/// Default placement strategy.
	///
	/// By default, MapsGL mask layers (ids prefixed with `mask::`) are positioned
	/// below the `building` layer and assigned the `.bottom` slot when available.
	/// Provide your own `placementProvider` to override this behavior.
	public var placementProvider: MapboxLayerPlacementProviding? = PlacementProvider { layer, map in
		var placement = Placement()
		if layer.id.hasPrefix("mask::") {
			if layer.id.hasSuffix("::land") || layer.id.hasSuffix("::water") {
				placement.position = .below("building")
				placement.slot = .bottom
			}
		}
		return placement
	}
}

// MARK: Feature Querying

extension MapboxMapController: RenderedFeatureQuerying {
	public func queryFeatures(in geometry: MapsGLMaps.QueryGeometry, layerIds: [String]?) async throws -> [MapsGLMaps.QueriedFeature] {
		let queryGeometry: RenderedQueryGeometryConvertible
		switch geometry {
		case .coordinate(let coordinate):
			queryGeometry = map.point(for: coordinate)
		case .point(let point):
			queryGeometry = point
		case .rect(let rect):
			queryGeometry = rect
		@unknown default:
			fatalError("Unknown geometry case")
		}
		
		let options = RenderedQueryOptions(layerIds: layerIds, filter: nil)
		let results = try await queryRenderedFeaturesAsync(with: queryGeometry, options: options)
		
		// Must convert each Mapbox queried feature result to a MapsGL `QueriedFeature`.
		return results.map { result in
			var json: [String: Any] = [:]
			var featureId: String? = nil
			var featureProperties: [String: Any] = [:]
			
			do {
				let jsonData = try JSONEncoder().encode(result.queriedFeature.feature)
				if let jsonObject = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
					json = jsonObject
				}
			} catch {
				//
			}
			
			if let id = json["id"] as? String {
				featureId = id
			}
			if let data = json["properties"] as? [String: Any] {
				featureProperties = data
			}
			
			return MapsGLMaps.QueriedFeature(
				id: featureId,
				source: result.queriedFeature.source,
				sourceLayer: result.queriedFeature.sourceLayer,
				properties: featureProperties
			)
		}
	}
	
	@MainActor
	private func queryRenderedFeaturesAsync(
		with geometry: RenderedQueryGeometryConvertible,
		options: RenderedQueryOptions
	) async throws -> [QueriedRenderedFeature] {
		try await withCheckedThrowingContinuation { continuation in
			map.queryRenderedFeatures(with: geometry, options: options) { result in
				continuation.resume(with: result)
			}
		}
	}
}

// MARK: Utility

extension MapboxMapController {
	/// Executes a closure once the Mapbox style is loaded, immediately if already loaded.
	/// Ensures callbacks are invoked on the main actor.
	private func doEnsuringStyleLoaded(_ closure: @escaping @MainActor () -> Void) {
		if self.isStyleLoaded {
			Task { @MainActor in
				closure()
			}
		} else {
			self.map.onStyleLoaded.observe { [weak self] _ in
                guard self != nil,
                      self?.isStyleLoaded == false else { return }
				self?.isStyleLoaded = true
				Task { @MainActor in
					closure()
				}
			}.store(in: &mapboxCancellables)
            
            // map.isStyleLoaded is `false` if custom data sources or layer resources are being loaded, which prevents
            // this internal `isStyleLoaded` flag from ever being set to true if the MapsGL map controller is instantiated
            // immedately after custom data sources/layers are added to the Mapbox map. So we also listen for the next
            // map idle signal to ensure this internal flag is properly assigned.
            self.map.onMapIdle.observeNext { [weak self] _ in
                guard self != nil,
                      self?.map.isStyleLoaded == true,
                      self?.isStyleLoaded == false else { return }
                self?.isStyleLoaded = true
                Task { @MainActor in
                    closure()
                }
            }.store(in: &mapboxCancellables)
		}
	}
	
	/// Type-safe slot setter for a concrete Mapbox layer type.
	internal func setSlot<T: MapboxMaps.Layer>(_ slot: MapboxMaps.Slot, id: String, as type: T.Type) throws {
		try map.updateLayer(withId: id, type: type) { (layer: inout T) in
			layer.slot = slot
		}
	}

	/// Dispatches to a concrete typed setter based on `LayerType`.
	internal func setSlot(_ slot: MapboxMaps.Slot, forLayerId id: String, type: MapboxMaps.LayerType) throws {
		switch type {
		case .background:       
			try setSlot(slot, id: id, as: BackgroundLayer.self)
		case .fill:             
			try setSlot(slot, id: id, as: FillLayer.self)
		case .line:             
			try setSlot(slot, id: id, as: LineLayer.self)
		case .symbol:           
			try setSlot(slot, id: id, as: SymbolLayer.self)
		case .raster:          
			try setSlot(slot, id: id, as: RasterLayer.self)
		case .circle:           
			try setSlot(slot, id: id, as: CircleLayer.self)
		case .heatmap:          
			try setSlot(slot, id: id, as: HeatmapLayer.self)
		case .hillshade:        
			try setSlot(slot, id: id, as: HillshadeLayer.self)
		case .fillExtrusion:    
			try setSlot(slot, id: id, as: FillExtrusionLayer.self)
		case .sky:              
			try setSlot(slot, id: id, as: SkyLayer.self)
		case .model:            
			try setSlot(slot, id: id, as: ModelLayer.self)
		case .locationIndicator:
			try setSlot(slot, id: id, as: LocationIndicatorLayer.self)
		case .custom:
			try setSlot(slot, id: id, as: CustomLayer.self)
		default:
			break
		}
	}
}

extension MapboxMaps.MapboxMap: ImageRegisteringMap {
	/// Registers an image for use in the style (e.g., `symbol` icons). Runs on the main actor.
	public func addImage(id: String, image: UIImage, sdf: Bool) throws {
		Task { @MainActor in
			try self.addImage(image, id: id, sdf: sdf)
		}
	}
}
