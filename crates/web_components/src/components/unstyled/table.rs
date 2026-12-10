//! Table markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "Table",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableHeader",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableBody",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableFooter",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableRow",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableHead",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableCell",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "TableCaption",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "SimpleTable",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "StripedTable",
    },
    ComponentInfo {
        family: "unstyled",
        module: "table",
        name: "SortableTable",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering table markup.
pub struct TableProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Stored alternating-row preference; the base table class builder currently does not read this flag.
    pub striped: bool,
    /// Stored row-hover preference; row styling is controlled separately by `TableRowProps`.
    pub hoverable: bool,
    /// Stored table size token; the base table class builder currently uses fixed typography.
    pub size: &'static str,
    /// Stored sticky-header preference; the base table class builder currently does not read this flag.
    pub sticky_header: bool,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
}

impl Default for TableProps {
    /// Creates the initial property values with `striped = false`, `hoverable = false`, `size = shared::SIZE_MD`, `sticky_header = false`.
    fn default() -> Self {
        Self {
            class: String::new(),
            attributes: BTreeMap::new(),
            striped: false,
            hoverable: false,
            size: shared::SIZE_MD,
            sticky_header: false,
            aria_label: String::new(),
            aria_described_by: String::new(),
        }
    }
}

/// Defines properties for a table section with fixed base classes and caller overrides.
macro_rules! simple_props {
    ($name:ident, $base:expr) => {
        #[derive(Clone, Debug, Default, Eq, PartialEq)]
        /// Class and named-attribute configuration for the generated component.
        pub struct $name {
            /// Additional CSS classes merged into the rendered element's class list.
            pub class: String,
            /// Additional named HTML attributes available to the renderer.
            pub attributes: BTreeMap<String, String>,
        }

        impl $name {
            /// Fixed base CSS classes for this table section.
            const BASE_CLASS: &'static str = $base;

            #[must_use]
            /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
            pub fn with_class(mut self, value: impl Into<String>) -> Self {
                self.class = value.into();
                self
            }

            #[must_use]
            /// Adds or replaces one named attribute and returns the updated properties.
            pub fn with_attribute(
                mut self,
                name: impl Into<String>,
                value: impl Into<String>,
            ) -> Self {
                self.attributes.insert(name.into(), value.into());
                self
            }

            #[must_use]
            /// Computes classes from `class`.
            pub fn build_classes(&self) -> String {
                shared::build_classes(&[Self::BASE_CLASS, self.class.as_str()])
            }
        }
    };
}

simple_props!(TableHeaderProps, "[&_tr]:border-b");
simple_props!(TableBodyProps, "[&_tr:last-child]:border-0");
simple_props!(
    TableFooterProps,
    "border-t bg-muted/50 font-medium [&>tr]:last:border-b-0"
);

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering table row markup.
pub struct TableRowProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Whether this item is currently selected.
    pub selected: bool,
    /// Whether to add pointer-cursor styling to the table row.
    pub clickable: bool,
    /// Client-side expression run by the click handler.
    pub on_click: String,
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering table head markup.
pub struct TableHeadProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Whether the header cell emits sortable styling, `data-sortable`, and `aria-sort`.
    pub sortable: bool,
    /// Sort direction token: `asc` maps to ascending, `desc` to descending, and other values to no declared order.
    pub sort_dir: String,
    /// Alignment token for content within the available space.
    pub align: String,
}

impl Default for TableHeadProps {
    /// Creates the initial property values with `sortable = false`.
    fn default() -> Self {
        Self {
            class: String::new(),
            attributes: BTreeMap::new(),
            sortable: false,
            sort_dir: String::new(),
            align: "left".to_string(),
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering table cell markup.
pub struct TableCellProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Alignment token for content within the available space.
    pub align: String,
}

impl Default for TableCellProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            class: String::new(),
            attributes: BTreeMap::new(),
            align: "left".to_string(),
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering table caption markup.
pub struct TableCaptionProps {
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
    /// Placement token used to position the component.
    pub position: String,
}

impl Default for TableCaptionProps {
    /// Creates the initial property values used by this component.
    fn default() -> Self {
        Self {
            class: String::new(),
            attributes: BTreeMap::new(),
            position: "top".to_string(),
        }
    }
}

impl TableProps {
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Sets `striped` and returns the updated properties.
    pub const fn with_striped(mut self, value: bool) -> Self {
        self.striped = value;
        self
    }

    #[must_use]
    /// Sets `hoverable` and returns the updated properties. Whether to include the component's hover styling.
    pub const fn with_hoverable(mut self, value: bool) -> Self {
        self.hoverable = value;
        self
    }

    #[must_use]
    /// Sets `size` and returns the updated properties. Size token used to choose dimensions, spacing, or typography.
    pub const fn with_size(mut self, value: &'static str) -> Self {
        self.size = value;
        self
    }

    #[must_use]
    /// Sets `sticky_header` and returns the updated properties.
    pub const fn with_sticky_header(mut self, value: bool) -> Self {
        self.sticky_header = value;
        self
    }

    #[must_use]
    /// Sets `aria_label` and returns the updated properties. Accessible name supplied to assistive technology.
    pub fn with_aria_label(mut self, value: impl Into<String>) -> Self {
        self.aria_label = value.into();
        self
    }

    #[must_use]
    /// Sets `aria_described_by` and returns the updated properties. IDs of elements that provide an accessible description.
    pub fn with_aria_described_by(mut self, value: impl Into<String>) -> Self {
        self.aria_described_by = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&["w-full caption-bottom text-sm", self.class.as_str()])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.aria_label.is_empty() {
            attrs.insert("aria-label".to_string(), self.aria_label.clone());
        }
        if !self.aria_described_by.is_empty() {
            attrs.insert(
                "aria-describedby".to_string(),
                self.aria_described_by.clone(),
            );
        }
        attrs.insert("role".to_string(), "table".to_string());
        attrs
    }
}

impl TableRowProps {
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Sets `selected` and returns the updated properties. Whether this item is currently selected.
    pub const fn with_selected(mut self, value: bool) -> Self {
        self.selected = value;
        self
    }

    #[must_use]
    /// Sets `clickable` and returns the updated properties.
    pub const fn with_clickable(mut self, value: bool) -> Self {
        self.clickable = value;
        self
    }

    #[must_use]
    /// Sets `on_click` and returns the updated properties. Client-side expression run by the click handler.
    pub fn with_on_click(mut self, value: impl Into<String>) -> Self {
        self.on_click = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `clickable`, `selected`, `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "border-b transition-colors duration-150",
            if self.clickable {
                "hover:bg-muted/50 cursor-pointer"
            } else {
                ""
            },
            if self.selected { "bg-muted" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if !self.on_click.is_empty() {
            attrs.insert("onclick".to_string(), self.on_click.clone());
        }
        if self.clickable {
            attrs
                .entry("tabindex".to_string())
                .or_insert_with(|| "0".to_string());
        }
        attrs
    }
}

impl TableHeadProps {
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Sets `sortable` and returns the updated properties.
    pub const fn with_sortable(mut self, value: bool) -> Self {
        self.sortable = value;
        self
    }

    #[must_use]
    /// Sets `sort_dir` and returns the updated properties.
    pub fn with_sort_dir(mut self, value: impl Into<String>) -> Self {
        self.sort_dir = value.into();
        self
    }

    #[must_use]
    /// Sets `align` and returns the updated properties. Alignment token for content within the available space.
    pub fn with_align(mut self, value: impl Into<String>) -> Self {
        self.align = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `align`, `sortable`, `class`.
    pub fn build_classes(&self) -> String {
        let align = match self.align.as_str() {
            "center" => "text-center",
            "right" => "text-right",
            _ => "text-left",
        };
        let sortable = if self.sortable {
            "cursor-pointer select-none hover:text-foreground"
        } else {
            ""
        };
        shared::build_classes(&[
            "h-12 px-4 font-medium text-muted-foreground",
            align,
            sortable,
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        let mut attrs = self.attributes.clone();
        if self.sortable {
            let aria_sort = match self.sort_dir.as_str() {
                "asc" => "ascending",
                "desc" => "descending",
                _ => "none",
            };
            attrs.insert("aria-sort".to_string(), aria_sort.to_string());
            attrs.insert("data-sortable".to_string(), "true".to_string());
            if !self.sort_dir.is_empty() {
                attrs.insert("data-sort-dir".to_string(), self.sort_dir.clone());
            }
        }
        attrs
    }
}

impl TableCellProps {
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Sets `align` and returns the updated properties. Alignment token for content within the available space.
    pub fn with_align(mut self, value: impl Into<String>) -> Self {
        self.align = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `align`, `class`.
    pub fn build_classes(&self) -> String {
        let align = match self.align.as_str() {
            "center" => "text-center",
            "right" => "text-right",
            _ => "text-left",
        };
        shared::build_classes(&["p-4", align, self.class.as_str()])
    }
}

impl TableCaptionProps {
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }

    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Sets `position` and returns the updated properties. Placement token used to position the component.
    pub fn with_position(mut self, value: impl Into<String>) -> Self {
        self.position = value.into();
        self
    }

    #[must_use]
    /// Computes classes from `position`, `class`.
    pub fn build_classes(&self) -> String {
        let position = if self.position == "top" {
            "caption-top"
        } else {
            "caption-bottom"
        };
        shared::build_classes(&[
            "mt-4 text-sm text-muted-foreground",
            position,
            self.class.as_str(),
        ])
    }
}

/// Renders `Table` with an optional prefix class before `props.class` without cloning props or attributes.
pub(crate) fn render_table_with_prefix(
    props: &TableProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let class_parts = [
        "w-full caption-bottom text-sm",
        prefix_class,
        props.class.as_str(),
    ];
    html! {
        div class="relative w-full overflow-auto" {
            table
                class=(shared::render_classes(&class_parts))
                role="table"
                aria-label=[shared::attr_or(attrs, "aria-label", &props.aria_label)]
                aria-describedby=[shared::attr_or(attrs, "aria-describedby", &props.aria_described_by)]
                id=[shared::attr_value(attrs, "id")]
                data-testid=[shared::attr_value(attrs, "data-testid")]
            {
                (children)
            }
        }
    }
}

#[must_use]
/// Renders a semantic table inside a horizontally scrollable wrapper, forwarding accessible labels, IDs, and test attributes. Children provide the table sections and cells.
pub fn Table(props: &TableProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_table_with_prefix(props, "", children)
}

/// Renders a table header with an optional prefix class before `props.class` without cloning props.
#[allow(clippy::needless_pass_by_value)]
pub(crate) fn render_table_header_with_prefix(
    props: &TableHeaderProps,
    prefix_class: &str,
    children: Markup,
) -> Markup {
    let attrs = &props.attributes;
    let class_parts = [
        TableHeaderProps::BASE_CLASS,
        prefix_class,
        props.class.as_str(),
    ];
    html! {
        thead
            class=(shared::render_classes(&class_parts))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

/// Renders a table footer with an optional prefix class before `props.class` without cloning props.
#[allow(clippy::needless_pass_by_value)]
pub(crate) fn render_table_footer_with_prefix(
    props: &TableFooterProps,
    prefix_class: &str,
    children: Markup,
) -> Markup {
    let attrs = &props.attributes;
    let class_parts = [
        TableFooterProps::BASE_CLASS,
        prefix_class,
        props.class.as_str(),
    ];
    html! {
        tfoot
            class=(shared::render_classes(&class_parts))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders the table header section with its configured classes and named attributes.
pub fn TableHeader(props: &TableHeaderProps, children: Markup) -> Markup {
    render_table_header_with_prefix(props, "", children)
}

#[must_use]
#[allow(clippy::needless_pass_by_value)]
/// Renders the table body section with its configured classes and named attributes.
pub fn TableBody(props: &TableBodyProps, children: Markup) -> Markup {
    let attrs = &props.attributes;
    let class_parts = [TableBodyProps::BASE_CLASS, props.class.as_str()];
    html! {
        tbody
            class=(shared::render_classes(&class_parts))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders the table footer section with its configured classes and named attributes.
pub fn TableFooter(props: &TableFooterProps, children: Markup) -> Markup {
    render_table_footer_with_prefix(props, "", children)
}

/// Renders `TableRow` with an optional prefix class before `props.class` without cloning props or attributes.
pub(crate) fn render_table_row_with_prefix(
    props: &TableRowProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let class_parts = [
        "border-b transition-colors duration-150",
        if props.clickable {
            "hover:bg-muted/50 cursor-pointer"
        } else {
            ""
        },
        if props.selected { "bg-muted" } else { "" },
        prefix_class,
        props.class.as_str(),
    ];
    html! {
        tr
            class=(shared::render_classes(&class_parts))
            onclick=[shared::attr_or(attrs, "onclick", &props.on_click)]
            tabindex=[shared::attr_or_default(attrs, "tabindex", props.clickable.then_some("0"))]
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders table row markup.
pub fn TableRow(props: &TableRowProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_table_row_with_prefix(props, "", children)
}

/// Renders `TableHead` with an optional prefix class before `props.class` without cloning props or attributes.
pub(crate) fn render_table_head_with_prefix(
    props: &TableHeadProps,
    prefix_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let align = match props.align.as_str() {
        "center" => "text-center",
        "right" => "text-right",
        _ => "text-left",
    };
    let sortable = if props.sortable {
        "cursor-pointer select-none hover:text-foreground"
    } else {
        ""
    };
    let class_parts = [
        "h-12 px-4 font-medium text-muted-foreground",
        align,
        sortable,
        prefix_class,
        props.class.as_str(),
    ];
    let aria_sort = if props.sortable {
        Some(match props.sort_dir.as_str() {
            "asc" => "ascending",
            "desc" => "descending",
            _ => "none",
        })
    } else {
        shared::attr_value(attrs, "aria-sort")
    };
    let data_sortable = if props.sortable {
        Some("true")
    } else {
        shared::attr_value(attrs, "data-sortable")
    };
    let data_sort_dir = if props.sortable && !props.sort_dir.is_empty() {
        Some(props.sort_dir.as_str())
    } else {
        shared::attr_value(attrs, "data-sort-dir")
    };
    html! {
        th
            class=(shared::render_classes(&class_parts))
            aria-sort=[aria_sort]
            data-sortable=[data_sortable]
            data-sort-dir=[data_sort_dir]
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            @if props.sortable {
                div class="flex items-center gap-2" {
                    (children)
                    span class="sort-indicator" aria-hidden="true" {
                        @if props.sort_dir == "asc" {
                            "↑"
                        } @else if props.sort_dir == "desc" {
                            "↓"
                        } @else {
                            "⇅"
                        }
                    }
                }
            } @else {
                (children)
            }
        }
    }
}

#[must_use]
/// Renders a header cell with alignment and optional sort indicators; sorting behavior is supplied by the application's event bindings.
pub fn TableHead(props: &TableHeadProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    render_table_head_with_prefix(props, "", children)
}

#[must_use]
/// Renders a semantic data cell containing the supplied markup.
pub fn TableCell(props: &TableCellProps, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let align = match props.align.as_str() {
        "center" => "text-center",
        "right" => "text-right",
        _ => "text-left",
    };
    let class_parts = ["p-4", align, props.class.as_str()];
    html! {
        td
            class=(shared::render_classes(&class_parts))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders table caption markup.
pub fn TableCaption(
    props: &TableCaptionProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children: &Markup = children.borrow();
    let attrs = &props.attributes;
    let position = if props.position == "top" {
        "caption-top"
    } else {
        "caption-bottom"
    };
    let class_parts = [
        "mt-4 text-sm text-muted-foreground",
        position,
        props.class.as_str(),
    ];
    html! {
        caption
            class=(shared::render_classes(&class_parts))
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (children)
        }
    }
}

#[must_use]
/// Renders simple table markup.
pub fn SimpleTable(props: &TableProps, children: Markup) -> Markup {
    Table(props, children)
}

#[must_use]
/// Returns the supplied properties with the stored `striped` flag set to true.
pub const fn withStripedProps(mut props: TableProps) -> TableProps {
    props.striped = true;
    props
}

#[must_use]
/// Delegates to `Table` for striped table markup.
pub fn StripedTable(props: &TableProps, children: Markup) -> Markup {
    Table(props, children)
}

#[must_use]
/// Delegates to `Table` with the supplied properties; sortable header state and client event bindings are supplied through the child markup.
pub fn SortableTable(props: &TableProps, children: Markup) -> Markup {
    Table(props, children)
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies table helpers cover defaults classes and attributes.
    fn table_helpers_cover_defaults_classes_and_attributes() {
        let props = TableProps::default();
        assert_eq!(props.size, shared::SIZE_MD);
        assert!(!props.striped);
        assert!(!props.hoverable);
        assert!(!props.sticky_header);
        assert_eq!(props.build_classes(), "w-full caption-bottom text-sm");
        let attrs = props
            .with_class("min-w-96")
            .with_aria_label("Invoices")
            .with_aria_described_by("invoice-help")
            .with_attribute("id", "invoices")
            .build_attributes();
        assert_eq!(attrs.get("role").map(String::as_str), Some("table"));
        assert_eq!(
            attrs.get("aria-label").map(String::as_str),
            Some("Invoices")
        );
        assert_eq!(
            attrs.get("aria-describedby").map(String::as_str),
            Some("invoice-help")
        );
        assert_eq!(attrs.get("id").map(String::as_str), Some("invoices"));
        assert_eq!(
            TableProps::default().with_class("min-w-96").build_classes(),
            "w-full caption-bottom text-sm min-w-96"
        );
        let striped = withStripedProps(TableProps::default());
        assert!(striped.striped);
    }

    #[test]
    /// Verifies section row head cell caption helpers cover variations.
    fn section_row_head_cell_caption_helpers_cover_variations() {
        assert_eq!(
            TableHeaderProps::default()
                .with_class("sticky")
                .build_classes(),
            "[&_tr]:border-b sticky"
        );
        assert_eq!(
            TableBodyProps::default().build_classes(),
            "[&_tr:last-child]:border-0"
        );
        assert_eq!(
            TableFooterProps::default().build_classes(),
            "border-t bg-muted/50 font-medium [&>tr]:last:border-b-0"
        );
        assert_eq!(
            TableRowProps::default()
                .with_clickable(true)
                .with_selected(true)
                .with_class("row")
                .build_classes(),
            "border-b transition-colors duration-150 hover:bg-muted/50 cursor-pointer bg-muted row"
        );
        let row_attrs = TableRowProps::default()
            .with_clickable(true)
            .with_on_click("selectRow()")
            .with_attribute("tabindex", "-1")
            .build_attributes();
        assert_eq!(
            row_attrs.get("onclick").map(String::as_str),
            Some("selectRow()")
        );
        assert_eq!(row_attrs.get("tabindex").map(String::as_str), Some("-1"));
        assert_eq!(
            TableHeadProps::default()
                .with_align("right")
                .with_sortable(true)
                .with_sort_dir("desc")
                .build_classes(),
            "h-12 px-4 font-medium text-muted-foreground text-right cursor-pointer select-none hover:text-foreground"
        );
        let head_attrs = TableHeadProps::default()
            .with_sortable(true)
            .with_sort_dir("asc")
            .build_attributes();
        assert_eq!(
            head_attrs.get("aria-sort").map(String::as_str),
            Some("ascending")
        );
        assert_eq!(
            head_attrs.get("data-sortable").map(String::as_str),
            Some("true")
        );
        assert_eq!(
            head_attrs.get("data-sort-dir").map(String::as_str),
            Some("asc")
        );
        assert_eq!(
            TableHeadProps::default()
                .with_sortable(true)
                .build_attributes()
                .get("aria-sort")
                .map(String::as_str),
            Some("none")
        );
        assert_eq!(
            TableCellProps::default()
                .with_align("center")
                .with_class("cell")
                .build_classes(),
            "p-4 text-center cell"
        );
        assert_eq!(
            TableCaptionProps::default().build_classes(),
            "mt-4 text-sm text-muted-foreground caption-top"
        );
        assert_eq!(
            TableCaptionProps::default()
                .with_position("bottom")
                .build_classes(),
            "mt-4 text-sm text-muted-foreground caption-bottom"
        );
    }

    #[test]
    /// Verifies table parts render real html and escape children.
    fn table_parts_render_real_html_and_escape_children() {
        let table = Table(
            &TableProps::default()
                .with_aria_label("Users")
                .with_attribute("data-testid", "users-table"),
            html! {
                (TableCaption(&TableCaptionProps::default(), html! { "<Caption>" }))
                (TableHeader(
                    &TableHeaderProps::default().with_attribute("id", "head"),
                    html! {
                        (TableRow(&TableRowProps::default(), html! {
                            (TableHead(&TableHeadProps::default().with_sortable(true).with_sort_dir("asc"), html! { "Name" }))
                            (TableHead(&TableHeadProps::default().with_sortable(true).with_sort_dir("desc"), html! { "Email" }))
                            (TableHead(&TableHeadProps::default().with_sortable(true), html! { "Role" }))
                        }))
                    },
                ))
                (TableBody(&TableBodyProps::default(), html! {
                    (TableRow(&TableRowProps::default().with_clickable(true).with_on_click("openUser()"), html! {
                        (TableCell(&TableCellProps::default(), html! { "<Ada>" }))
                    }))
                }))
                (TableFooter(&TableFooterProps::default(), html! { (TableRow(&TableRowProps::default(), html! {}) ) }))
            },
        )
        .into_string();
        assert!(table.starts_with("<div class=\"relative w-full overflow-auto\"><table class=\"w-full caption-bottom text-sm\""));
        assert!(table.contains("role=\"table\""));
        assert!(table.contains("aria-label=\"Users\""));
        assert!(table.contains("data-testid=\"users-table\""));
        assert!(table.contains("<caption class=\"mt-4 text-sm text-muted-foreground caption-top\">&lt;Caption&gt;</caption>"));
        assert!(table.contains("<thead class=\"[&amp;_tr]:border-b\" id=\"head\">"));
        assert!(
            table.contains("aria-sort=\"ascending\" data-sortable=\"true\" data-sort-dir=\"asc\"")
        );
        assert!(table.contains("<span class=\"sort-indicator\" aria-hidden=\"true\">↑</span>"));
        assert!(table.contains("<span class=\"sort-indicator\" aria-hidden=\"true\">↓</span>"));
        assert!(table.contains("<span class=\"sort-indicator\" aria-hidden=\"true\">⇅</span>"));
        assert!(table.contains("<tr class=\"border-b transition-colors duration-150 hover:bg-muted/50 cursor-pointer\" onclick=\"openUser()\" tabindex=\"0\">"));
        assert!(table.contains("<td class=\"p-4 text-left\">&lt;Ada&gt;</td>"));
        assert!(table.contains(
            "<tfoot class=\"border-t bg-muted/50 font-medium [&amp;&gt;tr]:last:border-b-0\">"
        ));
    }

    #[test]
    /// Verifies convenience tables render expected wrappers.
    fn convenience_tables_render_expected_wrappers() {
        let props = TableProps::default().with_attribute("id", "simple");
        let simple = SimpleTable(&props, html! { tbody {} }).into_string();
        assert!(simple.contains(
            "<table class=\"w-full caption-bottom text-sm\" role=\"table\" id=\"simple\">"
        ));
        let striped = StripedTable(&TableProps::default(), html! {}).into_string();
        assert!(striped.contains("<table class=\"w-full caption-bottom text-sm\" role=\"table\">"));
        let sortable =
            SortableTable(&TableProps::default().with_class("sortable"), html! {}).into_string();
        assert!(sortable.contains("class=\"w-full caption-bottom text-sm sortable\""));
    }

    #[test]
    /// Verifies builder methods cover every table prop variation and rendered attrs.
    fn builder_methods_cover_every_table_prop_variation_and_rendered_attrs() {
        let configured = TableProps::default()
            .with_striped(true)
            .with_hoverable(true)
            .with_size(shared::SIZE_LG)
            .with_sticky_header(true)
            .with_class("table-extra")
            .with_attribute("data-testid", "table");
        assert!(configured.striped);
        assert!(configured.hoverable);
        assert!(configured.sticky_header);
        assert_eq!(configured.size, shared::SIZE_LG);
        assert_eq!(
            configured.build_classes(),
            "w-full caption-bottom text-sm table-extra"
        );
        assert_eq!(
            configured
                .build_attributes()
                .get("data-testid")
                .map(String::as_str),
            Some("table")
        );

        let default_row_attrs = TableRowProps::default()
            .with_clickable(true)
            .build_attributes();
        assert_eq!(
            default_row_attrs.get("tabindex").map(String::as_str),
            Some("0")
        );
        assert_eq!(
            TableRowProps::default().build_classes(),
            "border-b transition-colors duration-150"
        );

        let center_head = TableHeadProps::default()
            .with_align("center")
            .with_class("head-extra")
            .with_attribute("id", "h")
            .build_classes();
        assert_eq!(
            center_head,
            "h-12 px-4 font-medium text-muted-foreground text-center head-extra"
        );
        assert_eq!(
            TableHeadProps::default()
                .with_sortable(true)
                .with_sort_dir("desc")
                .build_attributes()
                .get("aria-sort")
                .map(String::as_str),
            Some("descending")
        );
        assert!(TableHead(
            &TableHeadProps::default()
                .with_align("center")
                .with_attribute("id", "name"),
            html! { "Name" },
        )
        .into_string()
        .contains(r#"<th class="h-12 px-4 font-medium text-muted-foreground text-center" id="name">Name</th>"#));

        let cell = TableCell(
            &TableCellProps::default()
                .with_align("right")
                .with_class("cell-extra")
                .with_attribute("id", "amount"),
            html! { "$10" },
        )
        .into_string();
        assert!(cell.contains(r#"<td class="p-4 text-right cell-extra" id="amount">$10</td>"#));

        let caption = TableCaption(
            &TableCaptionProps::default()
                .with_class("caption-extra")
                .with_attribute("data-testid", "cap")
                .with_position("bottom"),
            html! { "Caption" },
        )
        .into_string();
        assert!(caption.contains("caption-bottom caption-extra"));
        assert!(caption.contains(r#"data-testid="cap""#));
    }
}
