//
//  StyleManagerExtensions.swift
//  
//
//  Created by Slipp Douglas Thompson on 3/1/24.
//

import MapsGLMaps
import MapboxMaps
import UIKit

enum PropertyKind: Int {
	case undefined = 0
	case constant = 1
	case expression = 2
	case transition = 3
}

extension MapboxMaps.StyleManager {
	/// Find the first layer which has an `id` matching the given `Regex`, and is of the given `LayerType`.
	public func firstLayer(matching regex: Regex<Substring>, type: MapboxMaps.LayerType = .line) -> MapboxMaps.LayerInfo? {
		self.allLayerIdentifiers.first { candidateLayer in
			candidateLayer.type == type && candidateLayer.id.contains(regex)
		}
	}
	
	/// Find the last layer which has an `id` matching the given `Regex`, and is of the given `LayerType`.
	public func lastLayer(matching regex: Regex<Substring>, type: MapboxMaps.LayerType = .line) -> MapboxMaps.LayerInfo? {
		self.allLayerIdentifiers.last { candidateLayer in
			candidateLayer.type == type && candidateLayer.id.contains(regex)
		}
	}
	
	/// The bottom-most administrative boundary layer id in the loaded style, or `nil` when it
	/// has none — the default ceiling for the ``SlotId/underlay`` slot on a classic style. A
	/// Mapbox Standard style does not expose its basemap layers, so this reports `nil` there.
	///
	/// Style order is bottom → top, so the first match wins.
	///
	/// - Parameter excludedIds: Layer ids to skip.
	func bottomMostAdminBoundaryLayerId(excluding excludedIds: Set<String> = []) -> String? {
		// `LayerInfo` carries only an id and a type, so the source layer costs a property read
		// per candidate. Only boundary lines and water polygons are of interest, so reading it
		// for lines and fills bounds that to a fraction of the style.
		let refs = self.allLayerIdentifiers.map { info in
			let readsSourceLayer = info.type == .line || info.type == .fill
			return StyleLayerRef(
				id: info.id,
				type: info.type.rawValue,
				sourceLayer: readsSourceLayer
					? self.layerProperty(for: info.id, property: "source-layer").value as? String
					: nil
			)
		}
		return StyleLayerRef.bottomMostAdminBoundaryId(in: refs, excluding: excludedIds)
	}
	
	public func layerStyleColorValue(id: String, property: String) -> MapsGLMaps.StyleValue<UIColor>? {
		guard layerExists(withId: id) else { return nil }

		let propertyValue = layerProperty(for: id, property: property)

		// MBMStylePropertyValueKind: 0=undefined, 1=constant, 2=expression, 3=transition
		if let rawExpression = propertyValue.value as? [Any], propertyValue.kind == .expression {
			return StyleValue.expression(Expression(rawExpression))
		}

		return nil
	}
}
