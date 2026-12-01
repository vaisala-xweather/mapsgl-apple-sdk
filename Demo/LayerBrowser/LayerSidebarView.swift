//
//  LayerSidebarView.swift
//  Demo
//

import MapsGLMaps
import SwiftUI

/// The layer browser's slide-in panel: search across every weather layer, grouped
/// into collapsible categories, with the active selection pinned at the top.
///
/// Model layers sit in their own Forecast Models group, one collapsible section per
/// model, so a model's fields are found by picking the model first.
struct LayerSidebarView : View {
	@ObservedObject var dataModel: WeatherLayersModel
	@Binding var isSidebarVisible: Bool

	@ObservedObject private var catalog = WeatherLayerCatalog.shared

	@State private var searchText = ""
	@State private var expandedCategories: Set<WeatherLayerCategory> = [.popular]
	@State private var isForecastModelsExpanded = false
	@State private var expandedModels: Set<WeatherService.ModelCode> = []
	@State private var isSelectionExpanded = false
	@FocusState private var isSearchFieldFocused: Bool

	var sideBarWidth: CGFloat = 320

	private var sections: [WeatherLayerCatalog.Section] {
		catalog.sections(matching: searchText)
	}

	private var modelSections: [WeatherLayerCatalog.ModelSection] {
		catalog.modelSections(matching: searchText)
	}

	private var selectedLayers: [WeatherLayerItem] {
		catalog.selectedLayers(in: dataModel.selectedLayerCodes)
	}

	private var isSearching: Bool {
		!searchText.trimmingCharacters(in: .whitespaces).isEmpty
	}

	var body: some View {
		ZStack {
			if UIDevice.current.userInterfaceIdiom == .phone {
				tapOutsideToClose
			}
			content
		}
		.onChange(of: isSidebarVisible) { isVisible in
			// The panel slides off screen rather than leaving the hierarchy, so its
			// search field would otherwise keep the keyboard up over the map.
			if !isVisible {
				isSearchFieldFocused = false
			}
		}
	}

	private var tapOutsideToClose: some View {
		GeometryReader { _ in
			EmptyView()
		}
		.contentShape(Rectangle())
		.opacity(isSidebarVisible ? 1 : 0)
		.onTapGesture {
			isSidebarVisible = false
		}
	}

	private var content: some View {
		GeometryReader { geometry in
			HStack(alignment: .top) {
				ZStack(alignment: .top) {
					XWColor.backgroundPrimary
						.edgesIgnoringSafeArea(.all)

					VStack(alignment: .leading, spacing: 0) {
						header
						searchField

						if catalog.isLoading && catalog.sections.isEmpty {
							ProgressView("Loading layers…")
								.font(XWFont.small)
								.frame(maxWidth: .infinity, maxHeight: .infinity)
						} else {
							list
						}
					}
				}
				.frame(width: sideBarWidth)
				.overlay(alignment: .trailing) {
					// A border, not a shadow, separates the panel from the map.
					Rectangle()
						.fill(XWColor.border)
						.frame(width: XWBorder.hairline)
				}
				.offset(x: isSidebarVisible ? 0 : -(sideBarWidth + geometry.safeAreaInsets.leading))
				.animation(XWMotion.layout, value: isSidebarVisible)

				Spacer()
			}
		}
	}

	private var header: some View {
		HStack {
			Text("Layers")
				.xwHeading()
				.foregroundStyle(XWColor.textPrimary)
			Spacer()
			menuCloseButton
		}
		.padding(.top, XWSpace.x5)
		.padding(.trailing, XWSpace.x5)
		// Clears the back button ``ExampleContainer`` floats over every example.
		.padding(.leading, ExampleChrome.horizontalPadding + ExampleChrome.backButtonSize + XWSpace.x3)
		.padding(.bottom, XWSpace.x3)
	}

	private var menuCloseButton: some View {
		Image(systemName: "xmark")
			.font(XWFont.subheader)
			.foregroundStyle(XWColor.textTertiary)
			.frame(width: 32, height: 32)
			.contentShape(Rectangle())
			.onTapGesture {
				isSidebarVisible.toggle()
			}
			.accessibilityLabel("Close layers")
	}

	private var searchField: some View {
		HStack(spacing: XWSpace.x2) {
			Image(systemName: "magnifyingglass")
				.font(XWFont.small)
				.foregroundStyle(XWColor.textTertiary)

			TextField("Search layers", text: $searchText)
				.focused($isSearchFieldFocused)
				.textFieldStyle(.plain)
				.font(XWFont.body)
				.autocorrectionDisabled()
				.textInputAutocapitalization(.never)
				.foregroundStyle(XWColor.textPrimary)

			if isSearching {
				Button {
					searchText = ""
				} label: {
					Image(systemName: "xmark.circle.fill")
						.font(XWFont.small)
						.foregroundStyle(XWColor.textTertiary)
				}
				.accessibilityLabel("Clear search")
			}
		}
		.padding(.horizontal, XWSpace.x3)
		.padding(.vertical, XWSpace.x3)
		.overlay(
			RoundedRectangle(cornerRadius: XWRadius.sm, style: .continuous)
				.strokeBorder(XWColor.border, lineWidth: XWBorder.width)
		)
		.padding(.horizontal, XWSpace.x5)
		.padding(.bottom, XWSpace.x3)
	}

	private var list: some View {
		List {
			if !isSearching {
				// Always rendered, even at zero, and collapsed by default: if this
				// section appeared or grew with the selection it would push the
				// category the user is tapping in out from under their finger.
				Section {
					DisclosureGroup(isExpanded: $isSelectionExpanded) {
						if selectedLayers.isEmpty {
							Text("No layers selected.")
								.xwSmall()
								.foregroundStyle(XWColor.textSecondary)
								.padding(.horizontal, XWSpace.x5)
								.padding(.vertical, XWSpace.x2)
								.listRowBackground(XWColor.backgroundPrimary)
								.listRowInsets(EdgeInsets())
						} else {
							ForEach(selectedLayers) { layer in
								// Out of its model's section, a model layer's title alone
								// doesn't say which model it draws from.
								row(for: layer, showsModel: true)
							}
						}
					} label: {
						sectionHeader("Selected", count: selectedLayers.count)
					}
					.listRowBackground(XWColor.backgroundPrimary)
					.listRowSeparatorTint(XWColor.borderSubtle)
				}
			}

			let modelSections = self.modelSections

			ForEach(sections) { section in
				categorySection(section)

				if section.category == .forecasts {
					forecastModelsSection(modelSections)
				}
			}

			if !sections.contains(where: { $0.category == .forecasts }) {
				forecastModelsSection(modelSections)
			}

			if sections.isEmpty && modelSections.isEmpty && isSearching {
				Text("No layers match “\(searchText)”.")
					.xwSmall()
					.foregroundStyle(XWColor.textSecondary)
					.frame(maxWidth: .infinity, alignment: .center)
					.listRowBackground(XWColor.backgroundPrimary)
			}
		}
		.listStyle(.plain)
		.tint(XWColor.textSecondary)
		.scrollContentBackground(.hidden)
		.scrollDismissesKeyboard(.interactively)
		.environment(\.defaultMinListRowHeight, 0)
	}

	private func categorySection(_ section: WeatherLayerCatalog.Section) -> some View {
		Section {
			DisclosureGroup(isExpanded: expansion(of: section.category, in: $expandedCategories)) {
				ForEach(section.layers) { layer in
					row(for: layer)
				}
			} label: {
				sectionHeader(section.category.title, count: section.layers.count)
			}
			.listRowBackground(XWColor.backgroundPrimary)
			.listRowSeparatorTint(XWColor.borderSubtle)
		}
	}

	/// Every model layer, one collapsible section per model.
	@ViewBuilder
	private func forecastModelsSection(_ modelSections: [WeatherLayerCatalog.ModelSection]) -> some View {
		if !modelSections.isEmpty {
			let isExpanded = Binding(
				get: { isSearching || isForecastModelsExpanded },
				set: { expanded in
					guard !isSearching else { return }
					isForecastModelsExpanded = expanded
				}
			)

			Section {
				DisclosureGroup(isExpanded: isExpanded) {
					ForEach(modelSections) { section in
						DisclosureGroup(isExpanded: expansion(of: section.model, in: $expandedModels)) {
							ForEach(section.layers) { layer in
								row(for: layer)
							}
						} label: {
							sectionHeader(section.title, count: section.layers.count)
						}
						.listRowBackground(XWColor.backgroundPrimary)
						.listRowSeparatorTint(XWColor.borderSubtle)
					}
				} label: {
					sectionHeader("Forecast Models", count: modelSections.reduce(0) { $0 + $1.layers.count })
				}
				.listRowBackground(XWColor.backgroundPrimary)
				.listRowSeparatorTint(XWColor.borderSubtle)
			}
		}
	}

	/// Whether the group `id` is expanded. Searching collapses the hierarchy: matches
	/// are worth seeing without a disclosure tap each.
	private func expansion<ID : Hashable>(of id: ID, in expanded: Binding<Set<ID>>) -> Binding<Bool> {
		Binding(
			get: { isSearching || expanded.wrappedValue.contains(id) },
			set: { isExpanded in
				guard !isSearching else { return }
				if isExpanded {
					expanded.wrappedValue.insert(id)
				} else {
					expanded.wrappedValue.remove(id)
				}
			}
		)
	}

	private func sectionHeader(_ title: String, count: Int) -> some View {
		HStack(spacing: XWSpace.x2) {
			Text(title)
				.xwSubheader()
				.foregroundStyle(XWColor.textPrimary)
			Text("\(count)")
				.xwDataValue()
				.foregroundStyle(XWColor.textSecondary)
		}
	}

	private func row(for layer: WeatherLayerItem, showsModel: Bool = false) -> some View {
		LayerRow(
			layer: layer,
			modelName: showsModel ? layer.model?.displayName : nil,
			isSelected: dataModel.selectedLayerCodes.contains(layer.code)
		) {
			toggle(layer.code)
		}
	}

	private func toggle(_ code: WeatherService.LayerCode) {
		if dataModel.selectedLayerCodes.contains(code) {
			dataModel.selectedLayerCodes.remove(code)
		} else {
			dataModel.selectedLayerCodes.insert(code)
		}
	}
}

/// One layer in the browser: thumbnail, title, and its one-line description, under
/// the name of the model it draws from where the row's section doesn't already say.
private struct LayerRow : View {
	let layer: WeatherLayerItem
	let modelName: String?
	let isSelected: Bool
	let onTap: () -> Void

	var body: some View {
		HStack(spacing: XWSpace.x3) {
			thumbnail

			VStack(alignment: .leading, spacing: XWSpace.x1) {
				if let modelName {
					Text(modelName)
						.xwOverline()
						.foregroundStyle(XWColor.textSecondary)
				}

				Text(layer.title)
					.xwSubheader()
					.foregroundStyle(XWColor.textPrimary)
					.fixedSize(horizontal: false, vertical: true)

				if !layer.summary.isEmpty {
					Text(layer.summary)
						.xwSmall()
						.foregroundStyle(XWColor.textSecondary)
						.lineLimit(2)
				}
			}

			Spacer(minLength: XWSpace.x1)

			if isSelected {
				// The one accent on this screen: which layers are drawing.
				Image(systemName: "checkmark")
					.font(XWFont.subheader)
					.foregroundStyle(XWColor.accent)
			}
		}
		.padding(.horizontal, XWSpace.x5)
		.padding(.vertical, XWSpace.x2)
		.contentShape(Rectangle())
		.onTapGesture(perform: onTap)
		.listRowBackground(isSelected ? XWColor.surfaceOverlay : XWColor.backgroundPrimary)
		.listRowSeparatorTint(XWColor.borderSubtle)
		.alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
		.listRowInsets(EdgeInsets())
		.accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
	}

	@ViewBuilder
	private var thumbnail: some View {
		if let url = layer.thumbnailURL {
			AsyncImage(url: url) { image in
				image.resizable().scaledToFill()
			} placeholder: {
				XWColor.backgroundTertiary
			}
			.frame(width: 34, height: 34)
			.clipShape(RoundedRectangle(cornerRadius: XWRadius.sm, style: .continuous))
		} else {
			RoundedRectangle(cornerRadius: XWRadius.sm, style: .continuous)
				.fill(XWColor.backgroundTertiary)
				.frame(width: 34, height: 34)
		}
	}
}

#Preview {
	LayerSidebarView(
		dataModel: WeatherLayersModel(),
		isSidebarVisible: .constant(true)
	)
}
