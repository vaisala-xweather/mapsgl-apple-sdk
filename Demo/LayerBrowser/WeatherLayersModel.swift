//
//  WeatherLayersModel.swift
//  Demo
//

import Combine
import Foundation
import MapsGLMaps

/// The layer browser's selection state.
class WeatherLayersModel : ObservableObject {
	@Published var selectedLayerCodes: Set<WeatherService.LayerCode>

	init(selectedLayerCodes: Set<WeatherService.LayerCode> = []) {
		self.selectedLayerCodes = selectedLayerCodes
	}
}

extension WeatherService.LayerCode {
	/// Whether this layer draws data-query text (e.g. temperature/wind-speed values at point locations), which visually competes with the base map's own place-name labels.
	///
	/// Decided by the layer's configuration, not its code: `waterways-text` is a `-text` code that labels the base map itself.
	func isDataQueryTextLayer(in service: WeatherService) -> Bool {
		switch service.layerConfiguration(for: self) {
		case let composite as any CompositeWeatherLayerConfiguration:
			composite.layers.contains { $0.layer is DataQueryLayerDescriptor }
		case let config as any WeatherLayerConfiguration:
			config.layer is DataQueryLayerDescriptor
		default:
			false
		}
	}
}

extension WeatherService.ModelCode {
	/// The regions a model code can name in its suffix, in the order a family's runs are listed.
	private static let regionSuffixes = ["conus", "alaska", "hawaii", "puerto-rico", "guam"]

	/// Where this model's region sorts within its family, or `nil` for a model with no region suffix.
	private var regionRank: Int? {
		Self.regionSuffixes.firstIndex { rawValue.hasSuffix("-\($0)") }
	}

	/// The model's name as the browser heads its section — `"NBM - CONUS"`, `"GFS"`.
	var displayName: String {
		let name = WeatherService.models[self]?.name ?? rawValue
		guard regionRank != nil,
			  name.hasSuffix(")"),
			  let open = name.firstIndex(of: "(")
		else { return name }

		let family = name[..<open].trimmingCharacters(in: .whitespaces)
		let region = name[name.index(after: open)..<name.index(before: name.endIndex)]
		return "\(family) - \(region)"
	}

	/// Orders models by family, then a family's regional runs CONUS first.
	static func browserOrder(_ lhs: Self, _ rhs: Self) -> Bool {
		let lhsFamily = lhs.displayName.components(separatedBy: " - ")[0]
		let rhsFamily = rhs.displayName.components(separatedBy: " - ")[0]
		let order = lhsFamily.localizedCompare(rhsFamily)
		guard order == .orderedSame else { return order == .orderedAscending }
		return (lhs.regionRank ?? -1) < (rhs.regionRank ?? -1)
	}
}

/// Addresses one row in the layer browser.
///
/// A row is one ``WeatherService/LayerCode``. A model's version of a layer has a code
/// of its own (`.nbmConusTemperatures`), so it is a row of its own, listed under its
/// model rather than under the base layer.
struct LayerRowID : Hashable, Identifiable {
	let code: WeatherService.LayerCode

	var id: String { code.rawValue }

	init(_ code: WeatherService.LayerCode) {
		self.code = code
	}
}

/// One selectable weather layer, with everything the browser renders precomputed.
struct WeatherLayerItem : Identifiable {
	let id: LayerRowID
	var title: String
	var summary: String
	var thumbnailURL: URL?
	var categories: [WeatherLayerCategory]

	/// The model this layer draws from, or `nil` for a blended layer.
	var model: WeatherService.ModelCode?

	/// Lowercased title, code, summary and model, joined once so filtering is a
	/// substring scan rather than several case-insensitive comparisons per row per
	/// keystroke.
	private(set) var searchHaystack: String

	var code: WeatherService.LayerCode { id.code }

	init(
		code: WeatherService.LayerCode,
		title: String,
		summary: String = "",
		thumbnailURL: URL? = nil,
		categories: [WeatherLayerCategory] = [],
		model: WeatherService.ModelCode? = nil
	) {
		self.id = LayerRowID(code)
		self.title = title
		self.summary = summary
		self.thumbnailURL = thumbnailURL
		self.categories = categories
		self.model = model
		self.searchHaystack = [title, code.rawValue, summary, model?.displayName ?? ""]
			.joined(separator: "\n")
			.lowercased()
	}

	func matches(_ lowercasedTerm: String) -> Bool {
		lowercasedTerm.isEmpty || searchHaystack.contains(lowercasedTerm)
	}
}

/// The categories the browser groups layers into, mirroring the weather API's own.
enum WeatherLayerCategory : String, CaseIterable, Identifiable, Comparable {
	case popular = "popular"
	case radarSatellite = "radar-satellite"
	case conditions = "conditions"
	case forecasts = "forecasts"
	case severe = "severe"
	case tropical = "tropical"
	case lightning = "lightning"
	case airQuality = "air-quality"
	case maritime = "maritime"
	case climate = "climate"
	case admin = "admin"
	case other = "other"

	var id: Self { self }

	var title: String {
		switch self {
		case .popular: "Popular"
		case .radarSatellite: "Radar/Satellite"
		case .conditions: "Conditions"
		case .forecasts: "Forecasts"
		case .severe: "Severe"
		case .tropical: "Tropical"
		case .lightning: "Lightning"
		case .airQuality: "Air Quality"
		case .maritime: "Maritime"
		case .climate: "Climate"
		case .admin: "Admin"
		case .other: "Other"
		}
	}

	/// Declaration order, so sections appear most-used first rather than alphabetically.
	private var rank: Int {
		Self.allCases.firstIndex(of: self) ?? Self.allCases.count
	}

	static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

	/// Maps a category name as the weather API spells it (`"Air Quality"`, `"Radar + Satellite"`).
	init?(apiName: String) {
		let slug = apiName
			.lowercased()
			.replacingOccurrences(of: " + ", with: "-")
			.replacingOccurrences(of: " ", with: "-")
		self.init(rawValue: slug)
	}
}

/// The browser's layer catalog: every layer, grouped and indexed once.
///
/// Blended layers are grouped by the weather API's categories. Model layers — some
/// 650 of them — are grouped by the model they draw from instead, so each model's
/// fields read as one list. Grouping is computed when metadata arrives, not on
/// demand, since rebuilding it per view update is not affordable at that size.
@MainActor
final class WeatherLayerCatalog : ObservableObject {
	static let shared = WeatherLayerCatalog()

	struct Section : Identifiable {
		let category: WeatherLayerCategory
		let layers: [WeatherLayerItem]

		var id: WeatherLayerCategory { category }
	}

	/// One model's layers, as the browser's Forecast Models group lists them.
	struct ModelSection : Identifiable {
		let model: WeatherService.ModelCode
		let layers: [WeatherLayerItem]

		var id: WeatherService.ModelCode { model }
		var title: String { model.displayName }
	}

	@Published private(set) var isLoading = false
	@Published private(set) var sections: [Section] = []
	@Published private(set) var modelSections: [ModelSection] = []
	@Published private(set) var layersByCode: [WeatherService.LayerCode : WeatherLayerItem] = [:]

	/// Region-specific layers are reachable through their composite parents.
	private static let regionSuffixes = ["-us", "-europe", "-japan", "-australia", "-new-zealand"]

	private var didLoad = false

	private init() {
		rebuild(with: Self.layers(metadata: [:]))
	}

	/// Fetches titles, descriptions, thumbnails and categories, then regroups. Runs once.
	func load(service: WeatherService) {
		guard !didLoad else { return }
		didLoad = true
		isLoading = true

		service.loadLayerMetadata { [weak self] result in
			Task { @MainActor in
				guard let self else { return }
				defer { self.isLoading = false }

				switch result {
				case .success(let metadata):
					let byId = Dictionary(metadata.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
					self.rebuild(with: Self.layers(metadata: byId))
				case .failure(let error):
					// The placeholder catalog stays usable; only titles and grouping suffer.
					print("Failed to fetch layer metadata: \(error)")
					self.didLoad = false
				}
			}
		}
	}

	/// Every browsable layer, described by `metadata` where it has an entry and titled
	/// by its raw value where it doesn't.
	///
	/// A model layer borrows its base layer's title, description and thumbnail: it
	/// draws the same field, and its model is named by the section it sits in.
	private static func layers(metadata byId: [String : WeatherLayerMetadata]) -> [WeatherLayerItem] {
		let baseLayers = WeatherService.LayerCode.allCases
			.filter { WeatherService.modelLayerRecipes[$0] == nil }
			.filter { code in !regionSuffixes.contains { code.rawValue.hasSuffix($0) } }
			.map { code in
				guard let entry = byId[code.rawValue] else {
					return WeatherLayerItem(code: code, title: code.rawValue, categories: [.other])
				}
				let categories = entry.categories.compactMap(WeatherLayerCategory.init(apiName:))
				return WeatherLayerItem(
					code: code,
					title: entry.title,
					summary: entry.description,
					thumbnailURL: entry.imageUrl,
					categories: categories.isEmpty ? [.other] : categories
				)
			}

		let modelLayers = WeatherService.modelLayerRecipes.map { code, recipe in
			let base = byId[recipe.base.rawValue]
			return WeatherLayerItem(
				code: code,
				title: base?.title ?? recipe.base.rawValue,
				summary: base?.description ?? "",
				thumbnailURL: base?.imageUrl,
				model: recipe.model
			)
		}

		return baseLayers + modelLayers
	}

	private func rebuild(with layers: [WeatherLayerItem]) {
		let sorted = layers.sorted(by: Self.titleOrder)

		layersByCode = Dictionary(sorted.map { ($0.code, $0) }, uniquingKeysWith: { first, _ in first })
		sections = Self.group(sorted.filter { $0.model == nil })
		modelSections = Self.groupByModel(sorted.filter { $0.model != nil })
	}

	/// Title order, with the code breaking ties so two models' rows never swap places.
	private static func titleOrder(_ lhs: WeatherLayerItem, _ rhs: WeatherLayerItem) -> Bool {
		let order = lhs.title.localizedCompare(rhs.title)
		return order == .orderedSame ? lhs.id.id < rhs.id.id : order == .orderedAscending
	}

	private static func group(_ layers: [WeatherLayerItem]) -> [Section] {
		var buckets: [WeatherLayerCategory : [WeatherLayerItem]] = [:]
		for layer in layers {
			for category in layer.categories {
				buckets[category, default: []].append(layer)
			}
		}

		return buckets
			.map { Section(category: $0.key, layers: $0.value) }
			.sorted { $0.category < $1.category }
	}

	private static func groupByModel(_ layers: [WeatherLayerItem]) -> [ModelSection] {
		var buckets: [WeatherService.ModelCode : [WeatherLayerItem]] = [:]
		for layer in layers {
			if let model = layer.model {
				buckets[model, default: []].append(layer)
			}
		}

		return buckets
			.map { ModelSection(model: $0.key, layers: $0.value) }
			.sorted { WeatherService.ModelCode.browserOrder($0.model, $1.model) }
	}

	/// Sections holding only the layers matching `term`, dropping any that empty out.
	func sections(matching term: String) -> [Section] {
		let needle = term.lowercased()
		guard !needle.isEmpty else { return sections }

		return sections.compactMap { section in
			let matched = section.layers.filter { $0.matches(needle) }
			return matched.isEmpty ? nil : Section(category: section.category, layers: matched)
		}
	}

	/// Model sections holding only the layers matching `term`, dropping any that empty out.
	func modelSections(matching term: String) -> [ModelSection] {
		let needle = term.lowercased()
		guard !needle.isEmpty else { return modelSections }

		return modelSections.compactMap { section in
			let matched = section.layers.filter { $0.matches(needle) }
			return matched.isEmpty ? nil : ModelSection(model: section.model, layers: matched)
		}
	}

	/// The selected layers, in catalog order, for the browser's pinned section.
	func selectedLayers(in selection: Set<WeatherService.LayerCode>) -> [WeatherLayerItem] {
		selection
			.compactMap { layersByCode[$0] }
			.sorted(by: Self.titleOrder)
	}
}
