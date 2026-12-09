//
//  MapLibreMapController.swift
//  MapsGL
//
//  Created by Nicholas Shipes on 9/12/25.
//

import Spatial
import Foundation
import OSLog
import Combine
import CoreLocation
import UIKit
import MapsGLCore
import MapsGLMaps
import MapLibre

private func runSynchronouslyOnMainThread(_ body: () -> Void) {
	if Thread.isMainThread {
		body()
	} else {
		DispatchQueue.main.sync {
			body()
		}
	}
}

/// Errors thrown by `MapLibreMapController`.
public enum MapLibreMapControllerError: Error {
	/// The requested operation requires a loaded style.
	case styleNotLoaded
}

/// A map controller implementation using the MapLibre SDK.
///
/// `MapLibreMapController` integrates MapsGL rendering layers with a `MapLibre.MLNMapView`
/// and provides lifecycle management for adding, removing, and reordering custom layers.
///
/// It supports custom renderer integration through `MapLibreLayerHost` and
/// `MLNCustomStyleLayer`, allowing MapsGL-compatible content to be rendered
/// atop a MapLibre-based map.
///
/// The controller ensures proper layer synchronization and defers operations
/// until the style is fully loaded to avoid premature access errors.
public final class MapLibreMapController : MapController<MapLibre.MLNMapView> {
	/// The host `beforeId` a layer was last added or moved with, kept so a re-add during a
	/// style reload can restore its position.
	private struct HostPlacement {
		let beforeId: String?
	}

	private var isStyleLoaded: Bool = false
	private var cancellables: Set<AnyCancellable> = []
	private var styleObservation: NSKeyValueObservation?
	private weak var tapGestureRecognizer: UITapGestureRecognizer?
	private var tapGestureTarget: MapLibreTapGestureTarget?
	private var pendingStyleActions: [() -> Void] = []
	private var placementByLayerId: [String: HostPlacement] = [:]
	/// The Metal layers a running ``reprojectSlots()`` has removed and queued for re-add, or
	/// `nil` outside one.
	private var reprojectedLayerIds: Set<String>?
	private let mapDelegateProxy: MapLibreMapDelegateProxy
	
	/// Creates a `MapLibreMapController` from a `MLNMapView`, using the map view's window.
	/// - Parameters:
	///   - map: The map view instance.
	///   - account: The associated Xweather account.
	///   - slotOptions: Configuration for the layer-ordering slots. See
	///     ``MapController/init(map:window:account:slotOptions:)``.
	public convenience init(
		map: MapLibre.MLNMapView,
		account: XweatherAccount,
		slotOptions: SlotRegistryOptions = SlotRegistryOptions()
	) {
		self.init(map: map, window: map.window, account: account, slotOptions: slotOptions)
	}
	
	/// Initializes the map controller with a MapLibre map view, optional window, and account.
	/// - Parameters:
	///   - map: The underlying MapLibre map view.
	///   - window: An optional window for context.
	///   - account: The associated Xweather account.
	///   - slotOptions: Configuration for the layer-ordering slots. See
	///     ``MapController/init(map:window:account:slotOptions:)``.
	public override init(
		map: MapLibre.MLNMapView,
		window: UIWindow? = nil,
		account: XweatherAccount,
		slotOptions: SlotRegistryOptions = SlotRegistryOptions()
	) {
		self.mapDelegateProxy = MapLibreMapDelegateProxy(owner: nil, forwardedDelegate: map.delegate)
		super.init(map: map, window: window, account: account, slotOptions: slotOptions)
		
		self.mapDelegateProxy.owner = self
		map.delegate = mapDelegateProxy
		
		self.styleObservation = map.observe(\.style, options: [.initial, .new]) { [weak self] _, change in
			guard let self = self else { return }
			if (change.newValue ?? nil) != nil {
				self.handleStyleReady()
			} else {
				self.isStyleLoaded = false
			}
		}
		
		// Interactions
		installInteractionForwarding()
		
		self.isStyleLoaded = map.style != nil
		initialize()
	}
	
	// MARK: Coordinate Conversions
	
	override public func point(for coordinate: CLLocationCoordinate2D) -> CGPoint {
		map.convert(coordinate, toPointTo: map)
	}
	
	override public func coordinate(for point: CGPoint) -> CLLocationCoordinate2D {
		map.convert(point, toCoordinateFrom: map)
	}
	
	// MARK: MapController
	
	public override func initialize() {
		doEnsuringStyleLoaded { [weak self] in
			guard let self = self else { return }
			self.performBaseInitialize()
		}
	}
	
	override public func moveLayer(id: String, beforeId: String?) throws {
		try super.moveLayer(id: id, beforeId: beforeId)
		let beforeId = hostBeforeId(forMovingLayerId: id, beforeId: beforeId)

		// Metal-hosted layers are backed by a custom style layer (`MLNCustomStyleLayer`)
		// plus a layer host. Re-inserting that custom style-layer object directly leaves
		// the custom layer in a state that breaks a later re-add of another such layer (a
		// removed-then-re-enabled data-query text layer fails to re-appear). Reposition
		// these the same way they were first inserted — remove and re-add through the
		// bridge, which rebuilds the custom layer cleanly.
		if let layer = getLayer(id: id), layer is any MapsGLMetalLayer {
			reprojectedLayerIds?.insert(id)
			removeFromMap(layer: layer)
			addToMap(layer: layer, beforeId: beforeId) { [weak self] in
				self?.invalidateLayerOrder()
			}
			return
		}

		placementByLayerId[id] = .init(beforeId: beforeId)
		doEnsuringStyleLoaded { [weak self] in
			guard let self = self, let style = self.map.style else { return }
			guard let targetLayer = style.layer(withIdentifier: id) else { return }
			style.removeLayer(targetLayer)
			self.insertLayer(targetLayer, beforeId: beforeId, style: style)
			self.invalidateLayerOrder()
		}
	}

	/// The MapLibre style's layer identifiers in draw order, bottom-most first, excluding
	/// MapsGL's own slot sentinels — they mark slot ceilings and draw nothing, so nothing that
	/// reasons about draw order should see them.
	public override func styleLayerOrder() -> [String] {
		(map.style?.layers.map(\.identifier) ?? []).filter { !SlotId.isSentinelStyleLayerId($0) }
	}
	
	// MARK: Adding/Removing MapsGL Resources
	
	/// MapsGL sources are read by MapsGL's own renderers, never by the MapLibre
	/// style, so there is nothing to bridge. Reports completion so callers
	/// awaiting a source add still proceed.
	public override func addToMap(source: some DataSource, onSourceAdded: (() -> Void)? = nil) {
		doEnsuringStyleLoaded { onSourceAdded?() }
	}
	
	/// No-op counterpart to ``addToMap(source:onSourceAdded:)`` — MapsGL sources
	/// are never added to the MapLibre style.
	public override func removeFromMap(source: any DataSource) {}
	
	public override func addToMap(layer: any MapsGLLayer, beforeId: String?, onLayerAdded: (() -> Void)?) {
		doEnsuringStyleLoaded { [weak self] in
			guard let self = self else { return }
			guard let style = self.map.style else { return }
			guard style.layer(withIdentifier: layer.id) == nil else { return }
			self.placementByLayerId[layer.id] = .init(beforeId: beforeId)
			let handleLayerAdded = { [weak self] in
				guard let self = self else { return }
				if let beforeId, beforeId.hasPrefix("mask::") {
					self.ensureLayer(beforeId, isAbove: layer.id, in: style)
				}
				onLayerAdded?()
			}
			
			do {
				if let metalLayer = layer as? any MapsGLMetalLayer {
					try self.addMapsGLMetalLayer(layer: metalLayer, beforeId: beforeId)
					handleLayerAdded()
				}
			} catch {
				Logger.map.fault("Failed to add layer to map: \(error.localizedDescription)")
			}
		}
	}
	
	public override func removeFromMap(layer: any MapsGLLayer) {
		if layer is any MapsGLMetalLayer {
			try? self.removeLayerHost(id: layer.id)
		}
		placementByLayerId.removeValue(forKey: layer.id)
		
		let removeAction: () -> Void = { [weak self] in
			guard let self = self else { return }
			if let style = self.map.style, let styleLayer = style.layer(withIdentifier: layer.id) {
				style.removeLayer(styleLayer)
			}
		}
		
		if isStyleLoaded, map.style != nil {
			removeAction()
		} else {
			pendingStyleActions.append(removeAction)
		}
	}
	
	public override func didRequestRedraw() {
		map.triggerRepaint()
		map.setNeedsDisplay()
	}

	public override func beforeIdForMaskLayers() -> String? {
		guard let style = map.style, style.layer(withIdentifier: "building") != nil else {
			return nil
		}
		return "building"
	}

	@MainActor
	private func performBaseInitialize() {
		// The fences have to be on the style before the first add resolves an anchor against
		// them.
		materializeSlotSentinels()
		super.initialize()
	}
	
	deinit {
		let map = self.map
		let mapDelegateProxy = self.mapDelegateProxy
		let tapGestureRecognizer = self.tapGestureRecognizer
		runSynchronouslyOnMainThread {
			if map.delegate === mapDelegateProxy {
				map.delegate = mapDelegateProxy.forwardedDelegate
			}
			if let tapGestureRecognizer {
				map.removeGestureRecognizer(tapGestureRecognizer)
			}
		}
	}
	
	// MARK: Layer Ordering Slots
	
	/// Materializes the per-slot sentinel layers and positions them, then re-anchors every
	/// slotted layer against the fences that moved.
	///
	/// MapLibre has no move primitive for a style layer, so repositioning a fence is a remove
	/// and re-insert, and the layers hanging from it do not follow — a fence move is always
	/// followed by a reprojection.
	public override func slotsDidChange() {
		guard !isProjectingSlots else { return }
		materializeSlotSentinels()
		super.slotsDidChange()
	}
	
	public override func reprojectSlots() throws {
		reprojectedLayerIds = []
		defer { reprojectedLayerIds = nil }
		try super.reprojectSlots()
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
		guard let style = map.style else {
			return super.resolveHostAnchor(forLayerId: id, slot: slot, rank: rank)
		}
		
		if let siblingId = siblingOnStyle(in: slot, above: rank, excluding: id, style: style) {
			return siblingId
		}
		
		let sentinelId = slot.sentinelStyleLayerId
		if style.layer(withIdentifier: sentinelId) != nil {
			return sentinelId
		}
		
		if let ceilingId = getSlotHostBeforeId(slot), style.layer(withIdentifier: ceilingId) != nil {
			return ceilingId
		}
		
		return firstSentinelOnStyle(above: slot, style: style)
	}
	
	/// The slot's configured ceiling, falling back for ``SlotId/underlay`` to the loaded
	/// style's bottom-most admin boundary — which is what puts weather layers under the
	/// basemap's borders without the caller naming a layer.
	public override func getSlotHostBeforeId(_ id: SlotId) -> String? {
		if let configuredId = super.getSlotHostBeforeId(id) {
			return configuredId
		}
		guard id == .underlay else { return nil }
		return bottomMostAdminBoundaryLayerId()
	}
	
	/// The nearest layer above in `slot` that the style holds (see ``slotSiblingIds(above:in:rank:)``).
	/// A slotted layer whose style layer is absent — added before the style loaded, or dropped
	/// by a style change — is skipped rather than anchored to, unless this reprojection pass has
	/// already queued its re-add: queued adds run in order, so it is back on the style by the
	/// time this layer's own re-add runs.
	@MainActor
	private func siblingOnStyle(in slot: SlotId, above rank: Int, excluding id: String, style: MapLibre.MLNStyle) -> String? {
		slotSiblingIds(above: id, in: slot, rank: rank).first { siblingId in
			style.layer(withIdentifier: siblingId) != nil
				|| reprojectedLayerIds?.contains(siblingId) == true
		}
	}
	
	/// The sentinel of the nearest slot above `slot` that the style holds.
	@MainActor
	private func firstSentinelOnStyle(above slot: SlotId, style: MapLibre.MLNStyle) -> String? {
		let order = listSlots().map(\.id)
		guard let index = order.firstIndex(of: slot) else { return nil }
		return order[(index + 1)...]
			.map(\.sentinelStyleLayerId)
			.first { style.layer(withIdentifier: $0) != nil }
	}
	
	/// The bottom-most administrative boundary layer id in the loaded style, or `nil` when it
	/// has none. Style order is bottom → top, so the first match wins.
	@MainActor
	private func bottomMostAdminBoundaryLayerId() -> String? {
		guard let style = map.style else { return nil }
		return StyleLayerRef.bottomMostAdminBoundaryId(in: style.layers.map(Self.styleLayerRef(for:)))
	}
	
	/// The parts of a MapLibre style layer the admin-boundary predicate reads. MapsGL's own
	/// Metal layers are `MLNCustomStyleLayer`s, reported as the host `custom` type the
	/// predicate rejects.
	private static func styleLayerRef(for layer: MapLibre.MLNStyleLayer) -> StyleLayerRef {
		let type: String? = switch layer {
			case is MapLibre.MLNCustomStyleLayer: "custom"
			case is MapLibre.MLNFillStyleLayer: "fill"
			default: nil
		}
		return StyleLayerRef(
			id: layer.identifier,
			type: type,
			sourceLayer: (layer as? MapLibre.MLNVectorStyleLayer)?.sourceLayerIdentifier
		)
	}
	
	/// Adds any missing slot sentinel to the style, then positions them all.
	///
	/// A sentinel is a hidden background layer marking one slot's ceiling. Layers are anchored
	/// below their own slot's sentinel, so adding one layer never has to re-insert the others,
	/// and the id is stable across style changes.
	@MainActor
	private func materializeSlotSentinels() {
		guard let style = map.style else { return }
		
		for slotId in listSlots().map(\.id) {
			let sentinelId = slotId.sentinelStyleLayerId
			guard style.layer(withIdentifier: sentinelId) == nil else { continue }
			let sentinel = MapLibre.MLNBackgroundStyleLayer(identifier: sentinelId)
			sentinel.backgroundOpacity = NSExpression(forConstantValue: 0)
			sentinel.isVisible = false
			style.addLayer(sentinel)
		}
		
		positionSlotSentinels()
	}
	
	/// Moves each sentinel to its slot's ceiling, walking the slots top → bottom so a lower
	/// slot's fence can hang from one already in place: a slot with no ceiling of its own sits
	/// directly below the fence above it.
	@MainActor
	private func positionSlotSentinels() {
		guard let style = map.style else { return }
		
		for slotId in listSlots().map(\.id).reversed() {
			guard let sentinel = style.layer(withIdentifier: slotId.sentinelStyleLayerId) else { continue }
			let ceilingId: String? = {
				if let configuredId = getSlotHostBeforeId(slotId), style.layer(withIdentifier: configuredId) != nil {
					return configuredId
				}
				return firstSentinelOnStyle(above: slotId, style: style)
			}()
			style.removeLayer(sentinel)
			insertLayer(sentinel, beforeId: ceilingId, style: style)
		}
	}
	
	// MARK: Private helpers
	
	private func addMapsGLMetalLayer(layer: some MapsGLMetalLayer, beforeId: String?) throws {
		guard let style = map.style else { return }
		if containsLayerHost(forId: layer.id) {
			guard style.layer(withIdentifier: layer.id) == nil else { return }
			try removeLayerHost(id: layer.id)
		}
		let customLayer = try MapLibreMapsGLLayer(map: self.map, layer: layer)
		try addLayerHost(customLayer.hostLayer)
		insertLayer(customLayer, beforeId: beforeId, style: style)
	}
	
	// MARK: Viewport Sync

	private func insertLayer(_ layer: MapLibre.MLNStyleLayer, beforeId: String?, style: MapLibre.MLNStyle) {
		if let beforeId, let sibling = style.layer(withIdentifier: beforeId) {
			style.insertLayer(layer, below: sibling)
		} else {
			style.addLayer(layer)
		}
	}

	private func insertLayer(_ layer: MapLibre.MLNStyleLayer, above sibling: MapLibre.MLNStyleLayer, style: MapLibre.MLNStyle) {
		style.insertLayer(layer, above: sibling)
	}

	private func handleStyleReady() {
		Task { @MainActor in
			self.isStyleLoaded = true
			await self.updateManagedLayersForStyle()
			let actions = self.pendingStyleActions
			self.pendingStyleActions.removeAll()
			for action in actions {
				action()
			}
		}
	}
	
	private func doEnsuringStyleLoaded(_ action: @escaping @MainActor () -> Void) {
		if isStyleLoaded, map.style != nil {
			Task { @MainActor in
				action()
			}
		} else {
			pendingStyleActions.append { [weak self] in
				guard self != nil else { return }
				Task { @MainActor in
					action()
				}
			}
		}
	}

	/// Re-adds every managed layer to the newly loaded style.
	///
	/// The new style brings its own layers and none of MapsGL's sentinels, so the fences are
	/// rebuilt first. A slotted layer's anchor is then re-resolved from its slot rather than
	/// reused: the cached anchor was resolved against the previous style, whose ceiling was a
	/// different layer. Restoring bottom → top means each layer's own siblings and fence are
	/// already in place by the time it is inserted.
	@MainActor
	private func updateManagedLayersForStyle() async {
		materializeSlotSentinels()
		
		for layer in managedLayersInPlacementOrder() {
			guard let style = map.style else { continue }
			guard style.layer(withIdentifier: layer.id) == nil else { continue }
			let beforeId = restorationBeforeId(forLayerId: layer.id)
			do {
				if let metalLayer = layer as? any MapsGLMetalLayer {
					try addMapsGLMetalLayer(layer: metalLayer, beforeId: beforeId)
				}
				placementByLayerId[layer.id] = .init(beforeId: beforeId)
				if let beforeId, beforeId.hasPrefix("mask::") {
					ensureLayer(beforeId, isAbove: layer.id, in: style)
				}
			} catch {
				Logger.map.fault("Failed to restore layer during style reload: \(error.localizedDescription)")
			}
		}
	}
	
	/// The anchor to re-insert a layer at on a freshly loaded style: resolved from its slot for
	/// a slotted layer, or the cached absolute pin for one placed by `beforeId`.
	@MainActor
	private func restorationBeforeId(forLayerId id: String) -> String? {
		guard let slotId = slot(forLayerId: id) else {
			return placementByLayerId[id]?.beforeId
		}
		return resolveHostAnchor(
			forLayerId: id,
			slot: slotId,
			rank: stackRank(forLayerId: id) ?? StackRank.default
		)
	}

	/// Every managed layer in the order it should be re-added to a style: slotted layers first,
	/// bottom slot → top slot and by stack rank inside each, then the layers pinned absolutely.
	///
	/// Re-adding a slot's layers bottom → top means each one's lower-ranked siblings are already
	/// on the style, so inserting it below the slot's fence puts it directly above them.
	@MainActor
	private func managedLayersInPlacementOrder() -> [any MapsGLLayer] {
		let layersByID = Dictionary(uniqueKeysWithValues: layers.map { ($0.id, $0) })
		let managedLayerIDs = Set(layersByID.keys)
		var visited = Set<String>()
		var orderedIDs: [String] = []

		for slotId in listSlots().map(\.id) {
			for layerID in layerIds(inSlot: slotId) where layersByID[layerID] != nil {
				guard visited.contains(layerID) == false else { continue }
				visited.insert(layerID)
				orderedIDs.append(layerID)
			}
		}

		// An unslotted layer names a host style layer, or occasionally another managed layer.
		// Keep the anchor-before-anchored walk so the latter still resolves.
		func visit(_ layerID: String) {
			guard visited.contains(layerID) == false else { return }
			visited.insert(layerID)
			if let beforeId = placementByLayerId[layerID]?.beforeId, managedLayerIDs.contains(beforeId) {
				visit(beforeId)
			}
			orderedIDs.append(layerID)
		}

		for layer in layers {
			visit(layer.id)
		}

		return orderedIDs.compactMap { layersByID[$0] }
	}

	private func ensureLayer(_ layerID: String, isAbove siblingID: String, in style: MapLibre.MLNStyle) {
		guard let layer = style.layer(withIdentifier: layerID),
			  let sibling = style.layer(withIdentifier: siblingID) else { return }
		style.removeLayer(layer)
		style.insertLayer(layer, above: sibling)
	}
	
	// MARK: Interactions
	
	private func installInteractionForwarding() {
		let tapGestureTarget = MapLibreTapGestureTarget(owner: self)
		let tapGestureRecognizer = UITapGestureRecognizer(target: tapGestureTarget, action: #selector(MapLibreTapGestureTarget.handleMapTap(_:)))
		tapGestureRecognizer.cancelsTouchesInView = false
		// A map tap waits for the map's multi-tap recognizers (double tap to zoom) to fail, so the
		// first tap of a double tap isn't forwarded as a map tap.
		for case let recognizer as UITapGestureRecognizer in map.gestureRecognizers ?? []
		where recognizer.numberOfTapsRequired > 1 {
			tapGestureRecognizer.require(toFail: recognizer)
		}
		map.addGestureRecognizer(tapGestureRecognizer)
		self.tapGestureTarget = tapGestureTarget
		self.tapGestureRecognizer = tapGestureRecognizer
	}
	
	fileprivate func handleMapMoved() {
		forwardMapMove()
	}
	
	fileprivate func handleMapMoveEnded() {
		forwardMapMoveEnd()
	}
	
	@objc
	fileprivate func handleMapTap(_ sender: UITapGestureRecognizer) {
		guard sender.state == .ended else { return }
		let point = sender.location(in: map)
		let coordinate = map.convert(point, toCoordinateFrom: map)
		forwardMapTap(to: point, coordinate: coordinate)
	}
}

// MARK: Feature Querying

extension MapLibreMapController: RenderedFeatureQuerying {
	
	@MainActor
	/// Queries rendered features visible within the provided geometry.
	public func queryFeatures(in geometry: QueryGeometry, layerIds: [String]?) async throws -> [QueriedFeature] {
		let styleLayerIdentifiers = layerIds.map(Set.init)
		let features: [any MLNFeature]
		
		switch geometry {
		case .coordinate(let coordinate):
			let point = map.convert(coordinate, toPointTo: map)
			features = map.visibleFeatures(at: point, styleLayerIdentifiers: styleLayerIdentifiers, predicate: nil)
		case .point(let point):
			features = map.visibleFeatures(at: point, styleLayerIdentifiers: styleLayerIdentifiers, predicate: nil)
		case .rect(let rect):
			features = map.visibleFeatures(in: rect, styleLayerIdentifiers: styleLayerIdentifiers, predicate: nil)
		@unknown default:
			features = []
		}
		
		let context = featureQueryContext(layerIds: layerIds)
		return features.map { feature in
			let geoJSON = feature.geoJSONDictionary()
			let properties = (geoJSON["properties"] as? [String: Any]) ?? feature.attributes
			let featureId = stringValue(feature.identifier) ?? stringValue(geoJSON["id"])
			let source = stringValue(geoJSON["source"]) ??
				stringValue(feature.attributes["source"]) ??
				context.source ??
				"unknown"
			let sourceLayer = stringValue(geoJSON["sourceLayer"]) ??
				stringValue(feature.attributes["sourceLayer"]) ??
			context.sourceLayer
			
			return QueriedFeature(
				id: featureId,
				source: source,
				sourceLayer: sourceLayer,
				properties: properties
			)
		}
	}
	
	private struct FeatureQueryContext {
		var source: String?
		var sourceLayer: String?
	}
	
	private func featureQueryContext(layerIds: [String]?) -> FeatureQueryContext {
		guard let style = map.style,
			  let layerIds,
			  !layerIds.isEmpty else {
			return .init()
		}
		
		let styleLayers = layerIds.compactMap { style.layer(withIdentifier: $0) }
		let sources = Set(styleLayers.compactMap { ($0 as? MLNForegroundStyleLayer)?.sourceIdentifier })
		let sourceLayers = Set(styleLayers.compactMap { ($0 as? MLNVectorStyleLayer)?.sourceLayerIdentifier })
		
		return FeatureQueryContext(
			source: sources.count == 1 ? sources.first : nil,
			sourceLayer: sourceLayers.count == 1 ? sourceLayers.first : nil
		)
	}
	
	private func stringValue(_ value: Any?) -> String? {
		switch value {
		case let string as String:
			return string
		case let number as NSNumber:
			return number.stringValue
		default:
			return nil
		}
	}
}


private final class MapLibreMapDelegateProxy: NSObject, MLNMapViewDelegate {
	weak var owner: MapLibreMapController?
	weak var forwardedDelegate: MLNMapViewDelegate?
	
	init(owner: MapLibreMapController?, forwardedDelegate: MLNMapViewDelegate?) {
		self.owner = owner
		self.forwardedDelegate = forwardedDelegate
	}

	override func responds(to aSelector: Selector!) -> Bool {
		super.responds(to: aSelector) || (forwardedDelegate?.responds(to: aSelector) ?? false)
	}

	override func forwardingTarget(for aSelector: Selector!) -> Any? {
		if forwardedDelegate?.responds(to: aSelector) == true {
			return forwardedDelegate
		}
		return super.forwardingTarget(for: aSelector)
	}
	
	func mapView(_ mapView: MLNMapView, regionIsChangingWith reason: MLNCameraChangeReason) {
		owner?.handleMapMoved()
		forwardedDelegate?.mapView?(mapView, regionIsChangingWith: reason)
	}
	
	func mapView(_ mapView: MLNMapView, regionDidChangeWith reason: MLNCameraChangeReason, animated: Bool) {
		owner?.handleMapMoveEnded()
		forwardedDelegate?.mapView?(mapView, regionDidChangeWith: reason, animated: animated)
	}
}

private final class MapLibreTapGestureTarget: NSObject {
	weak var owner: MapLibreMapController?

	init(owner: MapLibreMapController?) {
		self.owner = owner
	}

	@objc
	func handleMapTap(_ sender: UITapGestureRecognizer) {
		owner?.handleMapTap(sender)
	}
}

extension MapLibre.MLNMapView: ImageRegisteringMap {
	/// Registers an image with the current style.
	public func addImage(id: String, image: UIImage, sdf: Bool) throws {
		guard let style else {
			throw MapLibreMapControllerError.styleNotLoaded
		}
		let resolvedImage = sdf ? image.withRenderingMode(.alwaysTemplate) : image
		style.setImage(resolvedImage, forName: id)
	}
}
