//
//  ExampleListView.swift
//  Demo
//

import SwiftUI

/// The demo app's root: a searchable, grouped list of every example.
///
/// Laid out as an index rather than a set of cards — an overline naming each
/// category, a rule under it, and one line per example — which is the design
/// system's structure for a technical page.
struct ExampleListView: View {
    @State private var searchText = ""

    /// Slugs of the pushed examples.
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            ExampleIndex(searchText: searchText, path: $path)
                .navigationTitle("MapsGL Examples")
                .searchable(text: $searchText, prompt: "Search examples")
                .navigationDestination(for: String.self) { slug in
                    if let example = ExampleCatalog.example(slug: slug) {
                        ExampleContainer {
                            example.destination()
                        }
                        .navigationTitle(example.title)
                    }
                }
        }
    }
}

/// The list itself. A separate view so it can read the search state that
/// `searchable` provides to its content.
///
/// Opening an example while search is active ends the search first and pushes once
/// the search bar has finished animating away. Ending search restores the
/// navigation bar when that animation completes, so an example pushed any sooner
/// gets the bar — system back button and title included — over its full-bleed map,
/// despite ``ExampleContainer`` hiding it.
private struct ExampleIndex: View {
    let searchText: String
    @Binding var path: [String]

    @Environment(\.isSearching) private var isSearching
    @Environment(\.dismissSearch) private var dismissSearch

    /// How long ending search takes to animate before an example can be pushed.
    private static let searchDismissalDelay: Duration = .milliseconds(500)

    /// The example waiting for search to finish dismissing.
    @State private var pendingSlug: String?

    private var categories: [ExampleCategory] {
        ExampleCatalog.filtered(by: searchText)
    }

    var body: some View {
        List {
            ForEach(categories) { category in
                // The category label is the section's first row rather than its
                // header: a plain list pins a header, and a band of chrome
                // sliding over the rows is not how an index reads. Everything
                // here scrolls together.
                Section {
                    CategoryHeader(title: category.title)

                    ForEach(category.examples) { example in
                        Button {
                            open(example)
                        } label: {
                            ExampleRow(example: example)
                        }
                        .listRowBackground(XWColor.backgroundPrimary)
                        .listRowSeparatorTint(XWColor.borderSubtle)
                    }
                }
            }

            if categories.isEmpty {
                Text("No examples match \u{201C}\(searchText)\u{201D}.")
                    .xwSmall()
                    .foregroundStyle(XWColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, XWSpace.x8)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(XWColor.backgroundPrimary)
    }

    private func open(_ example: Example) {
        // A second tap while one is waiting would push twice.
        guard pendingSlug == nil else { return }

        guard isSearching else {
            path.append(example.slug)
            return
        }

        pendingSlug = example.slug
        dismissSearch()

        Task { @MainActor in
            try? await Task.sleep(for: Self.searchDismissalDelay)
            if let slug = pendingSlug {
                pendingSlug = nil
                path.append(slug)
            }
        }
    }
}

/// A category's overline and the rule that opens its section.
private struct CategoryHeader: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: XWSpace.x2) {
            Text(title)
                .xwOverline()
            XWDivider(color: XWColor.border)
        }
        .padding(.horizontal, XWSpace.x4)
        .padding(.top, XWSpace.x6)
        .padding(.bottom, XWSpace.x1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowInsets(EdgeInsets())
        .listRowBackground(XWColor.backgroundPrimary)
        .listRowSeparator(.hidden)
    }
}

private struct ExampleRow: View {
    let example: Example

    var body: some View {
        HStack(spacing: XWSpace.x2) {
            VStack(alignment: .leading, spacing: XWSpace.x1) {
                Text(example.title)
                    .xwBody()
                    .foregroundStyle(XWColor.textPrimary)
                Text(example.summary)
                    .xwSmall()
                    .foregroundStyle(XWColor.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // The disclosure a `NavigationLink` row would draw.
            Image(systemName: "chevron.forward")
                .font(XWFont.small.weight(.semibold))
                .foregroundStyle(XWColor.textTertiary)
        }
        .padding(.vertical, XWSpace.x2)
        .contentShape(Rectangle())
    }
}

#Preview {
    ExampleListView()
}
