//! Datepicker markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use super::input::{InputFeedback, InputInteraction};
use crate::components::{ComponentInfo, shared};
use chrono::{Datelike, Duration, NaiveDate, Utc};
use maud::{Markup, html};
use serde::Serialize;
use serde::ser::{SerializeMap, SerializeSeq, SerializeStruct, Serializer};
use std::collections::BTreeMap;
use std::fmt::Write as _;

/// Ordered map of named HTML attributes available to component renderers.
type Attrs = BTreeMap<String, String>;
/// Calendar-date wire format with a four-digit year, month, and day.
const ISO_DATE_FORMAT: &str = "%Y-%m-%d";

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize)]
/// Flags identifying the displayed month, today, and selected value within a calendar cell.
pub struct CalendarCellState {
    /// Whether the calendar cell belongs to the displayed month.
    pub current: bool,
    /// Whether the calendar cell represents today.
    pub today: bool,
    /// Whether this item is currently selected.
    pub selected: bool,
}

impl Serialize for CalendarCell {
    /// Serializes the day label, ISO value, `ariaLabel`, flattened calendar-state flags, and disabled state.
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        let mut output = serializer.serialize_struct("CalendarCell", 7)?;
        output.serialize_field("label", &self.label)?;
        output.serialize_field("value", &self.value)?;
        output.serialize_field("ariaLabel", &self.aria_label)?;
        output.serialize_field("current", &self.state.current)?;
        output.serialize_field("today", &self.state.today)?;
        output.serialize_field("selected", &self.state.selected)?;
        output.serialize_field("disabled", &self.disabled)?;
        output.end()
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
/// Visibility settings for the Today and Clear actions in the date-picker footer.
pub struct CalendarFooter {
    /// Whether the calendar footer omits its Today action.
    pub hide_today: bool,
    /// Whether the calendar footer omits its Clear action.
    pub hide_clear: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// One calendar-grid day with its submitted date, accessible label, selection flags, and availability.
pub struct CalendarCell {
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Selected date represented as `YYYY-MM-DD`; blank means no selected date.
    pub value: String,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// Current-month, today, and selected flags serialized into the calendar grid.
    pub state: CalendarCellState,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
/// Month selector entry with a numeric month value, label, and disabled state.
pub struct CalendarMonthOption {
    /// Selected date represented as `YYYY-MM-DD`; blank means no selected date.
    pub value: u32,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
    /// Whether the control is rendered in its disabled state.
    pub disabled: bool,
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// String-valued selector option used by the date-picker controls.
pub struct DatePickerSelectOption {
    /// Selected date represented as `YYYY-MM-DD`; blank means no selected date.
    pub value: String,
    /// Visible label displayed alongside the component's value or control.
    pub label: String,
}

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "datepicker",
        name: "DatePicker",
    },
    ComponentInfo {
        family: "unstyled",
        module: "datepicker",
        name: "DatePickerWithLabel",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering date picker markup.
pub struct DatePickerProps {
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Selected date represented as `YYYY-MM-DD`; blank means no selected date.
    pub value: String,
    /// Size token used to choose dimensions, spacing, or typography.
    pub size: &'static str,
    /// Disabled, read-only, and related interaction settings for the input.
    pub interaction: InputInteraction,
    /// Validation feedback configuration shown with the input.
    pub feedback: InputFeedback,
    /// Validation message displayed for an invalid value.
    pub error_message: String,
    /// Whether the component stretches to the full width of its container.
    pub full_width: bool,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the display element.
    pub display_class: String,
    /// Additional CSS classes for the popover element.
    pub popover_class: String,
    /// Additional CSS classes for the select element.
    pub select_class: String,
    /// Additional CSS classes for the nav button element.
    pub nav_button_class: String,
    /// Additional CSS classes for the day button element.
    pub day_button_class: String,
    /// Additional CSS classes for the footer button element.
    pub footer_button_class: String,
    /// Additional CSS classes for the weekday element.
    pub weekday_class: String,
    /// Additional CSS classes for the icon element.
    pub icon_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
    /// Earliest selectable `YYYY-MM-DD` date; blank leaves the lower bound unset.
    pub min: String,
    /// Latest selectable `YYYY-MM-DD` date; blank leaves the upper bound unset.
    pub max: String,
    /// First weekday index: Sunday is zero and Saturday is six; defaults to Sunday.
    pub week_starts_on: usize,
    /// Footer used when rendering this component.
    pub footer: CalendarFooter,
}

impl Default for DatePickerProps {
    /// Creates the initial property values with `size = shared::SIZE_MD`, `full_width = false`, `aria_invalid = false`, `week_starts_on = 0`.
    fn default() -> Self {
        Self {
            name: String::new(),
            id: String::new(),
            placeholder: String::new(),
            value: String::new(),
            size: shared::SIZE_MD,
            interaction: InputInteraction::default(),
            feedback: InputFeedback::default(),
            error_message: String::new(),
            full_width: false,
            class: String::new(),
            display_class: String::new(),
            popover_class: String::new(),
            select_class: String::new(),
            nav_button_class: String::new(),
            day_button_class: String::new(),
            footer_button_class: String::new(),
            weekday_class: String::new(),
            icon_class: String::new(),
            attributes: Attrs::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            aria_invalid: false,
            min: String::new(),
            max: String::new(),
            week_starts_on: 0,
            footer: CalendarFooter::default(),
        }
    }
}

impl DatePickerProps {
    #[must_use]
    /// Sets `name` and returns the updated properties. Name used to identify this value in forms or component state.
    pub fn with_name(mut self, value: impl Into<String>) -> Self {
        self.name = value.into();
        self
    }
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `value` and returns the updated properties. Current value used to render the component.
    pub fn with_value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }
    #[must_use]
    /// Sets `placeholder` and returns the updated properties. Prompt displayed while the input has no value.
    pub fn with_placeholder(mut self, value: impl Into<String>) -> Self {
        self.placeholder = value.into();
        self
    }
    #[must_use]
    /// Sets `error_message` and returns the updated properties. Validation message displayed for an invalid value.
    pub fn with_error(mut self, message: impl Into<String>) -> Self {
        self.feedback.error = true;
        self.error_message = message.into();
        self
    }
    #[must_use]
    /// Sets `interaction.required` and returns the updated properties.
    pub const fn with_required(mut self, value: bool) -> Self {
        self.interaction.required = value;
        self
    }
    #[must_use]
    /// Sets `interaction.disabled` and returns the updated properties.
    pub const fn with_disabled(mut self, value: bool) -> Self {
        self.interaction.disabled = value;
        self
    }
    #[must_use]
    /// Sets `interaction.read_only` and returns the updated properties.
    pub const fn with_read_only(mut self, value: bool) -> Self {
        self.interaction.read_only = value;
        self
    }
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
    /// Returns a trimmed named attribute value, or an empty string when the key is absent.
    pub fn attr_string(&self, key: &str) -> String {
        self.attributes
            .get(key)
            .map_or_else(String::new, |value| value.trim().to_string())
    }

    #[must_use]
    /// Chooses the explicit ID, then a nonempty custom `id` attribute, then a sanitized name; falls back to `datepicker`.
    pub fn control_id(&self) -> String {
        if !self.id.is_empty() {
            self.id.clone()
        } else if !self.attr_string("id").is_empty() {
            self.attr_string("id")
        } else if !self.name.is_empty() {
            sanitizeDOMID(&self.name, "datepicker")
        } else {
            "datepicker".to_string()
        }
    }

    #[must_use]
    /// Returns the control ID suffixed with `-value` for the submitted hidden field.
    pub fn hidden_input_id(&self) -> String {
        format!("{}-value", self.control_id())
    }
    #[must_use]
    /// Returns the control ID suffixed with `-calendar` for the calendar disclosure.
    pub fn popover_id(&self) -> String {
        format!("{}-calendar", self.control_id())
    }
    #[must_use]
    /// Returns the control ID suffixed with `-month` for the month selector.
    pub fn month_select_id(&self) -> String {
        format!("{}-month", self.control_id())
    }
    #[must_use]
    /// Returns the control ID suffixed with `-year` for the year selector.
    pub fn year_select_id(&self) -> String {
        format!("{}-year", self.control_id())
    }
    #[must_use]
    /// Returns the control ID suffixed with `-error` for its validation message.
    pub fn error_id(&self) -> String {
        format!("{}-error", self.control_id())
    }
    #[must_use]
    /// Sanitizes the control ID into the shared base for this picker's client-side signals.
    pub fn signal_base(&self) -> String {
        sanitizeSignalBase(&self.control_id(), "dp")
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_open` to isolate this client-side state.
    pub fn open_signal(&self) -> String {
        format!("{}_open", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_value` to isolate this client-side state.
    pub fn value_signal(&self) -> String {
        format!("{}_value", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_display` to isolate this client-side state.
    pub fn display_signal(&self) -> String {
        format!("{}_display", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_year` to isolate this client-side state.
    pub fn year_signal(&self) -> String {
        format!("{}_year", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_month` to isolate this client-side state.
    pub fn month_signal(&self) -> String {
        format!("{}_month", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_cells` to isolate this client-side state.
    pub fn cells_signal(&self) -> String {
        format!("{}_cells", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_today` to isolate this client-side state.
    pub fn today_signal(&self) -> String {
        format!("{}_today", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_can_prev` to isolate this client-side state.
    pub fn can_prev_signal(&self) -> String {
        format!("{}_can_prev", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_can_next` to isolate this client-side state.
    pub fn can_next_signal(&self) -> String {
        format!("{}_can_next", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_popover_top` to isolate this client-side state.
    pub fn popover_top_signal(&self) -> String {
        format!("{}_popover_top", self.signal_base())
    }
    #[must_use]
    /// Returns the picker's signal base suffixed with `_popover_left` to isolate this client-side state.
    pub fn popover_left_signal(&self) -> String {
        format!("{}_popover_left", self.signal_base())
    }

    #[must_use]
    /// Computes wrapper classes from `full_width`, `class`.
    pub fn build_wrapper_classes(&self) -> String {
        shared::build_classes(&[
            "relative",
            if self.full_width { "w-full" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes display classes from `size`, `feedback`, `display_class`.
    pub fn build_display_classes(&self) -> String {
        shared::build_classes(&[
            "flex w-full rounded-md border border-input bg-background pr-10 text-sm shadow-sm transition-[border-color,box-shadow] duration-150 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:cursor-not-allowed disabled:opacity-50",
            shared::input_size_classes(self.size),
            if self.feedback.error {
                "border-destructive focus-visible:ring-destructive"
            } else {
                ""
            },
            if self.feedback.success {
                "border-success focus-visible:ring-success"
            } else {
                ""
            },
            self.display_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes popover classes from `popover_class`.
    pub fn build_popover_classes(&self) -> String {
        shared::build_classes(&[
            "absolute z-50 mt-2 w-80 rounded-xl border border-border bg-popover p-4 text-popover-foreground shadow-lg",
            self.popover_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes select classes from `select_class`.
    pub fn build_select_classes(&self) -> String {
        shared::build_classes(&[
            "h-9 rounded-md border border-input bg-background px-2 text-sm",
            self.select_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes nav button classes from `nav_button_class`.
    pub fn build_nav_button_classes(&self) -> String {
        shared::build_classes(&[
            "inline-flex h-9 w-9 items-center justify-center rounded-md border border-border hover:bg-muted disabled:opacity-50",
            self.nav_button_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes day button classes from `day_button_class`.
    pub fn build_day_button_classes(&self) -> String {
        shared::build_classes(&[
            "inline-flex h-9 w-9 items-center justify-center rounded-md text-sm hover:bg-muted disabled:opacity-40",
            self.day_button_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes footer button classes from `footer_button_class`.
    pub fn build_footer_button_classes(&self) -> String {
        shared::build_classes(&[
            "inline-flex h-8 items-center rounded-md px-3 text-xs font-medium text-primary hover:bg-primary/10",
            self.footer_button_class.as_str(),
        ])
    }
}

#[must_use]
/// Sanitize domid for the component's rendered output.
pub fn sanitizeDOMID(value: &str, fallback: &str) -> String {
    let mut output = String::new();
    let mut last_dash = false;
    for ch in value.trim().chars() {
        if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
            output.push(ch);
            last_dash = false;
        } else if !last_dash {
            output.push('-');
            last_dash = true;
        }
    }
    let trimmed = output.trim_matches(['-', '_']).to_string();
    if trimmed.is_empty() {
        fallback.to_string()
    } else {
        trimmed
    }
}

#[must_use]
/// Sanitize signal base for the component's rendered output.
pub fn sanitizeSignalBase(value: &str, prefix: &str) -> String {
    let mut id = sanitizeDOMID(value, "datepicker").replace(['-', '.'], "_");
    if id
        .as_bytes()
        .first()
        .is_some_and(|byte| !byte.is_ascii_alphabetic() && *byte != b'_')
    {
        id = format!("{prefix}_{id}");
    }
    format!("{prefix}_{id}")
}

#[must_use]
/// Returns the date unchanged; `NaiveDate` already has no time-of-day component.
pub const fn normalizeDate(date: NaiveDate) -> NaiveDate {
    date
}

#[must_use]
/// Trims and parses a `YYYY-MM-DD` date, returning `None` for blank or invalid input.
pub fn parseISODate(value: &str) -> Option<NaiveDate> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return None;
    }
    NaiveDate::parse_from_str(trimmed, ISO_DATE_FORMAT).ok()
}

#[must_use]
/// Formats a calendar date as the `YYYY-MM-DD` value used by bindings and comparisons.
pub fn isoDateString(date: NaiveDate) -> String {
    let year = date.year();
    if (0..=9999).contains(&year) {
        format!("{year:04}-{:02}-{:02}", date.month(), date.day())
    } else {
        normalizeDate(date).format(ISO_DATE_FORMAT).to_string()
    }
}

#[must_use]
/// Returns display pattern for the current component configuration.
pub const fn resolveDisplayPattern() -> &'static str {
    "{month} {day}, {year}"
}

#[must_use]
/// Returns month year pattern for the current component configuration.
pub const fn resolveMonthYearPattern() -> &'static str {
    "{month} {year}"
}

#[must_use]
/// Returns full date pattern for the current component configuration.
pub const fn resolveFullDatePattern() -> &'static str {
    "{month} {day}, {year}"
}

#[must_use]
/// Computes apply pattern for the component's markup or client-side bindings.
pub fn applyPattern(pattern: &str, tokens: &[(&str, String)]) -> String {
    let mut result = pattern.to_string();
    for (key, value) in tokens {
        result = result.replace(&format!("{{{key}}}"), value);
    }
    result
}

/// Computes month name for the component's markup or client-side bindings.
fn month_name(month: u32) -> &'static str {
    let names = monthNames();
    let index = month.saturating_sub(1) as usize;
    names.get(index).copied().unwrap_or("")
}

#[must_use]
/// Format display value for the component's rendered output.
pub fn formatDisplayValue(value: &str) -> String {
    parseISODate(value).map_or_else(String::new, formatFullDateValue)
}

#[must_use]
/// Format month year value for the component's rendered output.
pub fn formatMonthYearValue(year: i32, month: u32) -> String {
    format!("{} {year}", month_name(month))
}

#[must_use]
/// Format full date value for the component's rendered output.
pub fn formatFullDateValue(date: NaiveDate) -> String {
    format!(
        "{} {}, {}",
        month_name(date.month()),
        date.day(),
        date.year()
    )
}

/// Computes today date for the component's markup or client-side bindings.
fn today_date() -> NaiveDate {
    Utc::now().date_naive()
}

/// Computes first of month for the component's markup or client-side bindings.
fn first_of_month(year: i32, month: u32) -> NaiveDate {
    NaiveDate::from_ymd_opt(year, month.clamp(1, 12), 1).unwrap_or(NaiveDate::MIN)
}

/// Computes the initial calendar view date from pre-parsed selected, min, and max bounds.
fn view_date_from_parsed(
    selected: Option<NaiveDate>,
    min_date: Option<NaiveDate>,
    max_date: Option<NaiveDate>,
    today: NaiveDate,
) -> NaiveDate {
    if let Some(selected) = selected {
        return selected;
    }
    let mut view_date = normalizeDate(today);
    if let Some(min_bound) = min_date
        && view_date < min_bound
    {
        view_date = min_bound;
    }
    if let Some(max_bound) = max_date
        && view_date > max_bound
    {
        view_date = max_bound;
    }
    view_date
}

#[must_use]
/// Computes view date for value for the component's markup or client-side bindings.
pub fn viewDateForValue(
    value: &str,
    min_value: &str,
    max_value: &str,
    today: NaiveDate,
) -> NaiveDate {
    view_date_from_parsed(
        parseISODate(value),
        parseISODate(min_value),
        parseISODate(max_value),
        today,
    )
}

/// Checks whether shifting by `delta` months remains within pre-parsed date bounds.
fn can_shift_month_parsed(
    year: i32,
    month: u32,
    delta: i32,
    min_date: Option<NaiveDate>,
    max_date: Option<NaiveDate>,
) -> bool {
    let month_zero = i64::from(month.saturating_sub(1).cast_signed());
    let shifted = month_zero + i64::from(delta);
    let Ok(target_year) = i32::try_from(i64::from(year) + shifted.div_euclid(12)) else {
        return false;
    };
    let Ok(target_month) = u32::try_from(shifted.rem_euclid(12) + 1) else {
        return false;
    };
    let Some(target_first) = NaiveDate::from_ymd_opt(target_year, target_month, 1) else {
        return false;
    };
    let Some(target_last) = (28..=31)
        .rev()
        .find_map(|day| NaiveDate::from_ymd_opt(target_year, target_month, day))
    else {
        return false;
    };

    if let Some(min_bound) = min_date
        && target_last < min_bound
    {
        return false;
    }
    if let Some(max_bound) = max_date
        && target_first > max_bound
    {
        return false;
    }
    true
}

#[must_use]
/// Computes can shift month for the component's markup or client-side bindings.
pub fn canShiftMonth(year: i32, month: u32, delta: i32, min_value: &str, max_value: &str) -> bool {
    can_shift_month_parsed(
        year,
        month,
        delta,
        parseISODate(min_value),
        parseISODate(max_value),
    )
}

/// Builds month selector options using pre-parsed min and max date bounds.
fn build_month_options_parsed(
    year: i32,
    min_date: Option<NaiveDate>,
    max_date: Option<NaiveDate>,
    names: &[&str],
) -> Vec<CalendarMonthOption> {
    names
        .iter()
        .enumerate()
        .map(|(idx, label)| {
            let bounds = u32::try_from(idx)
                .ok()
                .and_then(|index| index.checked_add(1))
                .and_then(|month| {
                    let first = NaiveDate::from_ymd_opt(year, month, 1)?;
                    let last = (28..=31)
                        .rev()
                        .find_map(|day| NaiveDate::from_ymd_opt(year, month, day))?;
                    Some((first, last))
                });
            let disabled = bounds.is_none_or(|(first, last)| {
                min_date.is_some_and(|min_bound| last < min_bound)
                    || max_date.is_some_and(|max_bound| first > max_bound)
            });
            CalendarMonthOption {
                value: u32::try_from(idx).unwrap_or(0),
                label: (*label).to_string(),
                disabled,
            }
        })
        .collect()
}

#[must_use]
/// Computes build month options for the component's markup or client-side bindings.
pub fn buildMonthOptions(
    year: i32,
    min_value: &str,
    max_value: &str,
    names: &[&str],
) -> Vec<CalendarMonthOption> {
    build_month_options_parsed(
        year,
        parseISODate(min_value),
        parseISODate(max_value),
        names,
    )
}

#[must_use]
/// Builds 42 calendar cells aligned to the requested week start, including adjacent-month days. ISO minimum and maximum bounds disable out-of-range days; unrepresentable dates produce disabled empty cells.
pub fn buildCalendarCells(
    year: i32,
    month: u32,
    selected_value: &str,
    today_value: &str,
    min_value: &str,
    max_value: &str,
    week_start: usize,
) -> Vec<CalendarCell> {
    let first_and_offset = NaiveDate::from_ymd_opt(year, month.clamp(1, 12), 1).and_then(|first| {
        let offset = (first.weekday().num_days_from_sunday() as usize + 7 - week_start.min(6)) % 7;
        Some((first, i64::try_from(offset).ok()?))
    });

    let mut cells = Vec::with_capacity(42);
    for idx in 0..42 {
        let Some(day) = first_and_offset.and_then(|(first, offset)| {
            first.checked_add_signed(Duration::days(i64::from(idx) - offset))
        }) else {
            cells.push(CalendarCell {
                label: String::new(),
                value: String::new(),
                aria_label: String::new(),
                state: CalendarCellState {
                    current: false,
                    today: false,
                    selected: false,
                },
                disabled: true,
            });
            continue;
        };
        let value = isoDateString(day);
        let disabled = (!min_value.is_empty() && value.as_str() < min_value)
            || (!max_value.is_empty() && value.as_str() > max_value);
        let is_today = value == today_value;
        let is_selected = value == selected_value;
        cells.push(CalendarCell {
            label: day.day().to_string(),
            value,
            aria_label: formatFullDateValue(day),
            state: CalendarCellState {
                current: day.month() == month,
                today: is_today,
                selected: is_selected,
            },
            disabled,
        });
    }
    cells
}

#[must_use]
/// Computes year bounds for the component's markup or client-side bindings.
pub fn yearBounds(props: &DatePickerProps, today: NaiveDate) -> (i32, i32) {
    let view_date = viewDateForValue(&props.value, &props.min, &props.max, today);
    let mut start_year = view_date.year() - 10;
    let mut end_year = view_date.year() + 10;

    if let Some(min_date) = parseISODate(&props.min) {
        start_year = min_date.year();
    }
    if let Some(max_date) = parseISODate(&props.max) {
        end_year = max_date.year();
        if props.min.is_empty() {
            start_year = max_date.year() - 120;
        }
    }
    if !props.min.is_empty() && props.max.is_empty() && start_year > end_year {
        end_year = start_year + 20;
    }
    if start_year > end_year {
        (end_year, start_year)
    } else {
        (start_year, end_year)
    }
}

#[must_use]
/// Computes year select options for the component's markup or client-side bindings.
pub fn yearSelectOptions(props: &DatePickerProps) -> Vec<DatePickerSelectOption> {
    let (start_year, end_year) = yearBounds(props, today_date());
    (start_year..=end_year)
        .map(|year| DatePickerSelectOption {
            value: year.to_string(),
            label: year.to_string(),
        })
        .collect()
}

#[must_use]
/// Computes month select options for the component's markup or client-side bindings.
pub fn monthSelectOptions() -> Vec<DatePickerSelectOption> {
    monthNames()
        .iter()
        .enumerate()
        .map(|(idx, label)| DatePickerSelectOption {
            value: idx.to_string(),
            label: (*label).to_string(),
        })
        .collect()
}

#[must_use]
/// Computes day cell date for the component's markup or client-side bindings.
pub fn dayCellDate(props: &DatePickerProps, index: usize, today: NaiveDate) -> Option<NaiveDate> {
    if index >= 42 {
        return None;
    }
    let view_date = viewDateForValue(&props.value, &props.min, &props.max, today);
    let first = first_of_month(view_date.year(), view_date.month());
    let offset =
        (first.weekday().num_days_from_sunday() as usize + 7 - props.week_starts_on.min(6)) % 7;
    first.checked_add_signed(Duration::days(
        i64::try_from(index).ok()? - i64::try_from(offset).ok()?,
    ))
}

#[must_use]
/// Computes day cell label for the component's markup or client-side bindings.
pub fn dayCellLabel(props: &DatePickerProps, idx: usize) -> String {
    dayCellDate(props, idx, today_date()).map_or_else(String::new, |date| date.day().to_string())
}

#[must_use]
/// Computes day cell aria label for the component's markup or client-side bindings.
pub fn dayCellAriaLabel(props: &DatePickerProps, idx: usize) -> String {
    dayCellDate(props, idx, today_date()).map_or_else(String::new, formatFullDateValue)
}

#[must_use]
/// Computes js string literal for the component's markup or client-side bindings.
pub fn jsStringLiteral(value: &str) -> String {
    serde_json::to_string(value).unwrap_or_default()
}

#[must_use]
/// Computes date picker state jsprelude for the component's markup or client-side bindings.
pub const fn datePickerStateJSPrelude() -> &'static str {
    "const pad = (value) => String(value).padStart(2, '0');"
}

#[must_use]
/// Computes initial display value for the component's markup or client-side bindings.
pub fn initialDisplayValue(props: &DatePickerProps) -> String {
    if props.value.is_empty() {
        String::new()
    } else {
        formatDisplayValue(&props.value)
    }
}

#[must_use]
/// Returns placeholder for the current component configuration.
pub fn resolvePlaceholder(props: &DatePickerProps) -> String {
    if props.placeholder.is_empty() {
        "Select a date".to_string()
    } else {
        props.placeholder.clone()
    }
}

/// Serializes a `CalendarCell` with keys sorted alphabetically to match `serde_json::Map`.
struct SortedCalendarCell<'a>(&'a CalendarCell);

impl Serialize for SortedCalendarCell<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut output = serializer.serialize_struct("CalendarCell", 7)?;
        output.serialize_field("ariaLabel", &self.0.aria_label)?;
        output.serialize_field("current", &self.0.state.current)?;
        output.serialize_field("disabled", &self.0.disabled)?;
        output.serialize_field("label", &self.0.label)?;
        output.serialize_field("selected", &self.0.state.selected)?;
        output.serialize_field("today", &self.0.state.today)?;
        output.serialize_field("value", &self.0.value)?;
        output.end()
    }
}

/// Serializes a slice of `CalendarCell` values using sorted object keys without an intermediate DOM.
struct SortedCells<'a>(&'a [CalendarCell]);

impl Serialize for SortedCells<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut seq = serializer.serialize_seq(Some(self.0.len()))?;
        for cell in self.0 {
            seq.serialize_element(&SortedCalendarCell(cell))?;
        }
        seq.end()
    }
}

/// Serializes a `CalendarMonthOption` with keys sorted alphabetically to match `serde_json::Map`.
struct SortedMonthOption<'a>(&'a CalendarMonthOption);

impl Serialize for SortedMonthOption<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut output = serializer.serialize_struct("CalendarMonthOption", 3)?;
        output.serialize_field("disabled", &self.0.disabled)?;
        output.serialize_field("label", &self.0.label)?;
        output.serialize_field("value", &self.0.value)?;
        output.end()
    }
}

/// Serializes a slice of `CalendarMonthOption` values using sorted object keys.
struct SortedMonthOptions<'a>(&'a [CalendarMonthOption]);

impl Serialize for SortedMonthOptions<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut seq = serializer.serialize_seq(Some(self.0.len()))?;
        for option in self.0 {
            seq.serialize_element(&SortedMonthOption(option))?;
        }
        seq.end()
    }
}

/// Direct-serialization payload for `DatePicker` signals matching `serde_json::Map` key order.
struct DatePickerSignalsPayload<'a> {
    base: &'a str,
    can_next: bool,
    can_prev: bool,
    cells: &'a [CalendarCell],
    display: &'a str,
    max: &'a str,
    min: &'a str,
    month: u32,
    month_label: &'a str,
    month_names: [&'static str; 12],
    month_options: &'a [CalendarMonthOption],
    today: &'a str,
    value: &'a str,
    week_start: usize,
    year: i32,
}

/// Writes one `{base}_{suffix}` entry reusing `key` buffer without per-key heap allocation.
fn write_signal_entry<M: SerializeMap, V: Serialize + ?Sized>(
    map: &mut M,
    key: &mut String,
    prefix_len: usize,
    suffix: &str,
    value: &V,
) -> Result<(), M::Error> {
    key.truncate(prefix_len);
    key.push_str(suffix);
    map.serialize_entry(key.as_str(), value)
}

impl Serialize for DatePickerSignalsPayload<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(20))?;
        let mut key = String::with_capacity(self.base.len() + 24);
        key.push_str(self.base);
        key.push('_');
        let prefix = key.len();
        write_signal_entry(&mut map, &mut key, prefix, "can_next", &self.can_next)?;
        write_signal_entry(&mut map, &mut key, prefix, "can_prev", &self.can_prev)?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "cells",
            &SortedCells(self.cells),
        )?;
        write_signal_entry(&mut map, &mut key, prefix, "display", self.display)?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "display_pattern",
            resolveDisplayPattern(),
        )?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "full_date_pattern",
            resolveFullDatePattern(),
        )?;
        write_signal_entry(&mut map, &mut key, prefix, "max", self.max)?;
        write_signal_entry(&mut map, &mut key, prefix, "min", self.min)?;
        write_signal_entry(&mut map, &mut key, prefix, "month", &self.month)?;
        write_signal_entry(&mut map, &mut key, prefix, "month_label", self.month_label)?;
        write_signal_entry(&mut map, &mut key, prefix, "month_names", &self.month_names)?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "month_options",
            &SortedMonthOptions(self.month_options),
        )?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "month_year_pattern",
            resolveMonthYearPattern(),
        )?;
        write_signal_entry(&mut map, &mut key, prefix, "open", &false)?;
        write_signal_entry(&mut map, &mut key, prefix, "popover_left", &0_i32)?;
        write_signal_entry(&mut map, &mut key, prefix, "popover_top", &0_i32)?;
        write_signal_entry(&mut map, &mut key, prefix, "today", self.today)?;
        write_signal_entry(&mut map, &mut key, prefix, "value", self.value)?;
        write_signal_entry(&mut map, &mut key, prefix, "week_start", &self.week_start)?;
        write_signal_entry(&mut map, &mut key, prefix, "year", &self.year)?;
        map.end()
    }
}

/// Pre-computed date context shared between signal serialization and calendar grid rendering.
struct DatePickerContext<'a> {
    control_id: String,
    base: String,
    today: NaiveDate,
    selected_value: &'a str,
    display_value: String,
    min_date: Option<NaiveDate>,
    max_date: Option<NaiveDate>,
    view_date: NaiveDate,
}

impl<'a> DatePickerContext<'a> {
    /// Builds the shared render context with a single `Utc::now()` call and one parse per bound.
    fn build(props: &'a DatePickerProps) -> Self {
        let control_id = props.control_id();
        let base = sanitizeSignalBase(&control_id, "dp");
        let today = today_date();
        let selected_value = props.value.trim();
        let selected_date = parseISODate(selected_value);
        let min_date = parseISODate(&props.min);
        let max_date = parseISODate(&props.max);
        let view_date = view_date_from_parsed(selected_date, min_date, max_date, today);
        let display_value = selected_date.map_or_else(String::new, formatFullDateValue);
        Self {
            control_id,
            base,
            today,
            selected_value,
            display_value,
            min_date,
            max_date,
            view_date,
        }
    }
}

/// Serializes date-picker signals directly from pre-parsed bounds without building a JSON DOM.
fn build_signals_from_context(props: &DatePickerProps, ctx: &DatePickerContext<'_>) -> String {
    let today_value = isoDateString(ctx.today);
    let month_names = monthNames();
    let month_label = formatMonthYearValue(ctx.view_date.year(), ctx.view_date.month());
    let month_options = build_month_options_parsed(
        ctx.view_date.year(),
        ctx.min_date,
        ctx.max_date,
        &month_names,
    );
    let cells = buildCalendarCells(
        ctx.view_date.year(),
        ctx.view_date.month(),
        ctx.selected_value,
        &today_value,
        &props.min,
        &props.max,
        props.week_starts_on,
    );
    let payload = DatePickerSignalsPayload {
        base: &ctx.base,
        can_next: can_shift_month_parsed(
            ctx.view_date.year(),
            ctx.view_date.month(),
            1,
            ctx.min_date,
            ctx.max_date,
        ),
        can_prev: can_shift_month_parsed(
            ctx.view_date.year(),
            ctx.view_date.month(),
            -1,
            ctx.min_date,
            ctx.max_date,
        ),
        cells: &cells,
        display: &ctx.display_value,
        max: &props.max,
        min: &props.min,
        month: ctx.view_date.month0(),
        month_label: &month_label,
        month_names,
        month_options: &month_options,
        today: &today_value,
        value: ctx.selected_value,
        week_start: props.week_starts_on.min(6),
        year: ctx.view_date.year(),
    };
    let mut buf = Vec::with_capacity(6144);
    if serde_json::to_writer(&mut buf, &payload).is_ok() {
        String::from_utf8(buf).unwrap_or_default()
    } else {
        String::new()
    }
}

#[must_use]
/// Computes build signals for the component's markup or client-side bindings.
pub fn buildSignals(props: &DatePickerProps) -> String {
    let ctx = DatePickerContext::build(props);
    build_signals_from_context(props, &ctx)
}

#[must_use]
/// Computes day label expr for the component's markup or client-side bindings.
pub fn dayLabelExpr(props: &DatePickerProps, idx: usize) -> String {
    format!("((${}[{}] || {{}}).label || '')", props.cells_signal(), idx)
}

#[must_use]
/// Computes popover style expr for the component's markup or client-side bindings.
pub fn popoverStyleExpr(props: &DatePickerProps) -> String {
    format!(
        "'top:' + ${} + 'px;left:' + ${} + 'px;display:' + (${} ? 'block' : 'none')",
        props.popover_top_signal(),
        props.popover_left_signal(),
        props.open_signal()
    )
}

/// Computes optional for the component's markup or client-side bindings.
const fn optional(value: &str) -> Option<&str> {
    if value.is_empty() { None } else { Some(value) }
}

/// Value describing calendar grid in component rendering.
struct CalendarGrid<'a> {
    props: &'a DatePickerProps,
    base: &'a str,
    view_date: NaiveDate,
}

impl maud::Render for CalendarGrid<'_> {
    /// Appends the component's HTML representation to the supplied output buffer.
    fn render_to(&self, output: &mut String) {
        let props = self.props;
        let base = self.base;
        let mut weekday_classes = String::new();
        maud::Render::render_to(
            &maud::display(shared::class_list(&[
                "text-center text-xs font-medium text-muted-foreground",
                props.weekday_class.as_str(),
            ])),
            &mut weekday_classes,
        );
        output.push_str("<div class=\"mt-3 grid grid-cols-7 gap-1\">");
        for weekday in weekdayNames(props.week_starts_on) {
            output.push_str("<div class=\"");
            output.push_str(&weekday_classes);
            output.push_str("\">");
            output.push_str(weekday);
            output.push_str("</div>");
        }
        output.push_str("</div><div class=\"mt-2 grid grid-cols-7 gap-1\">");
        let mut day_btn_classes = String::new();
        maud::Render::render_to(
            &maud::display(shared::class_list(&[
                "inline-flex h-9 w-9 items-center justify-center rounded-md text-sm hover:bg-muted disabled:opacity-40",
                props.day_button_class.as_str(),
            ])),
            &mut day_btn_classes,
        );
        let first = first_of_month(self.view_date.year(), self.view_date.month());
        let offset =
            (first.weekday().num_days_from_sunday() as usize + 7 - props.week_starts_on.min(6)) % 7;
        let offset_i64 = i64::try_from(offset).ok();
        for idx in 0_i64..42 {
            let day =
                offset_i64.and_then(|off| first.checked_add_signed(Duration::days(idx - off)));
            output.push_str("<button type=\"button\" class=\"");
            output.push_str(&day_btn_classes);
            output.push_str("\" aria-label=\"");
            if let Some(date) = day {
                let _ = write!(
                    output,
                    "{} {}, {}",
                    month_name(date.month()),
                    date.day(),
                    date.year()
                );
            }
            let _ = write!(
                output,
                "\" data-on:click=\"if ((${base}_cells[{idx}] || {{}}).value) {{ ${base}_value = (${base}_cells[{idx}] || {{}}).value; ${base}_open = false }}\" data-attr:disabled=\"(${base}_cells[{idx}] || {{}}).disabled\" data-attr:aria-label=\"(${base}_cells[{idx}] || {{}}).ariaLabel\" data-attr:aria-pressed=\"String(Boolean((${base}_cells[{idx}] || {{}}).selected))\"><span data-text=\"((${base}_cells[{idx}] || {{}}).label || '')\">"
            );
            if let Some(date) = day {
                let _ = write!(output, "{}", date.day());
            }
            output.push_str("</span></button>");
        }
        output.push_str("</div>");
    }
}

/// Renders the calendar disclosure popover for `DatePicker` reusing the precomputed context.
fn render_calendar_popover(props: &DatePickerProps, ctx: &DatePickerContext<'_>) -> Markup {
    let control_id = ctx.control_id.as_str();
    let base = ctx.base.as_str();
    let nav_button_classes = props.build_nav_button_classes();
    let select_classes = props.build_select_classes();
    let footer_button_classes = props.build_footer_button_classes();
    html! {
        div
            id=(maud::display(format_args!("{control_id}-calendar")))
            role="dialog"
            aria-label="Calendar"
            class=(props.build_popover_classes())
            style="display:none"
            data-attr:style=(maud::display(format_args!("'top:' + ${base}_popover_top + 'px;left:' + ${base}_popover_left + 'px;display:' + (${base}_open ? 'block' : 'none')")))
            data-on:keydown=(maud::display(format_args!("if (evt.key === 'Escape') {{ evt.preventDefault(); ${base}_open = false }}")))
        {
            div class="flex items-center justify-between gap-2" {
                button type="button" class=(&nav_button_classes) aria-label="Previous month" data-on:click=(maud::display(format_args!("${base}_month = ${base}_month - 1"))) data-attr:disabled=(maud::display(format_args!("!${base}_can_prev"))) { "‹" }
                div class="flex min-w-0 flex-1 items-center gap-2" {
                    select id=(maud::display(format_args!("{control_id}-month"))) class=(maud::display(shared::class_list(&[select_classes.as_str(), "min-w-0 flex-1"]))) aria-label="Month" disabled[props.interaction.disabled || props.interaction.read_only] data-bind=(maud::display(format_args!("{base}_month"))) data-on:change=(maud::display(format_args!("${base}_month = Number(evt.target.value)"))) {
                        @for (idx, month) in monthNames().iter().enumerate() {
                            option value=(idx) { (month) }
                        }
                    }
                    select id=(maud::display(format_args!("{control_id}-year"))) class=(maud::display(shared::class_list(&[select_classes.as_str(), "w-28 shrink-0"]))) aria-label="Year" disabled[props.interaction.disabled || props.interaction.read_only] data-bind=(maud::display(format_args!("{base}_year"))) data-on:change=(maud::display(format_args!("${base}_year = Number(evt.target.value)"))) {
                        @for year in 2020..=2035 {
                            option value=(year) { (year) }
                        }
                    }
                }
                button type="button" class=(&nav_button_classes) aria-label="Next month" data-on:click=(maud::display(format_args!("${base}_month = ${base}_month + 1"))) data-attr:disabled=(maud::display(format_args!("!${base}_can_next"))) { "›" }
            }
            (CalendarGrid { props, base, view_date: ctx.view_date })
            @if !props.footer.hide_today || !props.footer.hide_clear {
                div class="mt-3 flex items-center justify-between gap-2 border-t border-border pt-3" {
                    div class="flex items-center gap-2" {
                        @if !props.footer.hide_today {
                            button type="button" class=(&footer_button_classes) data-on:click=(maud::display(format_args!("${base}_value = ${base}_today"))) { "Today" }
                        }
                    }
                    @if !props.footer.hide_clear {
                        button type="button" class=(&footer_button_classes) data-on:click=(maud::display(format_args!("${base}_value = ''; ${base}_display = ''"))) { "Clear" }
                    }
                }
            }
        }
    }
}

#[must_use]
/// Renders the date input, calendar disclosure, month/year controls, and day grid with client-side date-selection bindings.
pub fn DatePicker(props: &DatePickerProps) -> Markup {
    let ctx = DatePickerContext::build(props);
    let signals = build_signals_from_context(props, &ctx);
    let control_id = ctx.control_id.as_str();
    let base = ctx.base.as_str();
    let described_by = if props.aria_described_by.is_empty() && props.feedback.error {
        std::borrow::Cow::Owned(format!("{control_id}-error"))
    } else {
        std::borrow::Cow::Borrowed(props.aria_described_by.as_str())
    };
    let placeholder = if props.placeholder.is_empty() {
        "Select a date"
    } else {
        props.placeholder.as_str()
    };
    html! {
        div
            class=(props.build_wrapper_classes())
            data-signals=(signals)
            data-on:click__outside=(maud::display(format_args!("${base}_open = false")))
            data-on:resize__window=(maud::display(format_args!("if (${base}_open) {{ /* reposition */ }}")))
            data-on:scroll__window=(maud::display(format_args!("if (${base}_open) {{ /* reposition */ }}")))
        {
            input
                type="hidden"
                id=(maud::display(format_args!("{control_id}-value")))
                name=[optional(&props.name)]
                value=[optional(&props.value)]
                disabled[props.interaction.disabled]
                data-on:change=(maud::display(format_args!("${base}_value = evt.target.value")));

            div class="relative" {
                input
                    type="text"
                    id=(control_id)
                    value=[optional(&ctx.display_value)]
                    placeholder=[optional(placeholder)]
                    class=(props.build_display_classes())
                    required[props.interaction.required]
                    disabled[props.interaction.disabled]
                    readonly[props.interaction.read_only]
                    aria-label=[optional(&props.aria_label)]
                    aria-describedby=[optional(&described_by)]
                    aria-invalid=[if props.feedback.error || props.aria_invalid { Some("true") } else { None }]
                    data-attr:value=(maud::display(format_args!("${base}_display")))
                    data-attr:aria-expanded=(maud::display(format_args!("String(${base}_open)")))
                    data-on:input=(maud::display(format_args!("evt.target.value = ${base}_display")))
                    data-on:paste="evt.preventDefault()"
                    data-on:drop="evt.preventDefault()"
                    data-on:click=(maud::display(format_args!("${base}_open = true")))
                    data-on:keydown=(maud::display(format_args!("if (evt.key === 'Enter' || evt.key === 'ArrowDown') {{ evt.preventDefault(); ${base}_open = true }}")));
                button
                    type="button"
                    aria-label="Open calendar"
                    disabled[props.interaction.disabled || props.interaction.read_only]
                    class="absolute inset-y-0 right-0 flex items-center pr-3"
                    data-attr:aria-expanded=(maud::display(format_args!("String(${base}_open)")))
                    data-on:click=(maud::display(format_args!("evt.preventDefault(); ${base}_open = !${base}_open")))
                {
                    svg class=(maud::display(shared::class_list(&["h-4 w-4", props.icon_class.as_str()]))) xmlns="http://www.w3.org/2000/svg" fill="none" viewBox="0 0 24 24" stroke="currentColor" stroke-width="1.8" {
                        path stroke-linecap="round" stroke-linejoin="round" d="M8 2v3m8-3v3M3.75 9.75h16.5M5.25 5.25h13.5A1.5 1.5 0 0 1 20.25 6.75v12A1.5 1.5 0 0 1 18.75 20.25H5.25a1.5 1.5 0 0 1-1.5-1.5v-12A1.5 1.5 0 0 1 5.25 5.25Z" {}
                    }
                }
            }

            (render_calendar_popover(props, &ctx))
            @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
                p id=(maud::display(format_args!("{control_id}-error"))) class="mt-1.5 text-xs text-destructive" role="alert" { (&props.error_message) }
            }
        }
    }
}

#[must_use]
/// Renders the date picker with a visible label and optional supporting text.
pub fn DatePickerWithLabel(props: &DatePickerProps, label: &str, helperText: &str) -> Markup {
    html! {
        div class="space-y-1.5" {
            @if !label.is_empty() {
                label for=(props.control_id()) class=(shared::build_classes(&["text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70", if props.feedback.error { "text-destructive" } else { "" }])) {
                    (label)
                    @if props.interaction.required {
                        span class="ml-1 text-destructive" aria-label="required" { "*" }
                    }
                }
            }
            (DatePicker(props))
            @if !helperText.is_empty() && !props.feedback.error {
                p class="text-xs text-muted-foreground" { (helperText) }
            }
        }
    }
}

#[must_use]
/// Computes month names for the component's markup or client-side bindings.
pub const fn monthNames() -> [&'static str; 12] {
    [
        "January",
        "February",
        "March",
        "April",
        "May",
        "June",
        "July",
        "August",
        "September",
        "October",
        "November",
        "December",
    ]
}

#[must_use]
/// Computes weekday names for the component's markup or client-side bindings.
pub fn weekdayNames(week_starts_on: usize) -> Vec<&'static str> {
    let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
    days.into_iter()
        .cycle()
        .skip(week_starts_on.min(6))
        .take(7)
        .collect()
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies calendar boundaries keep all slots and disable unrepresentable dates.
    fn calendar_boundaries_keep_all_slots_and_disable_unrepresentable_dates()
    -> Result<(), &'static str> {
        use crate::components::unstyled::datetimepicker;

        for boundary in [NaiveDate::MIN, NaiveDate::MAX] {
            let first = NaiveDate::from_ymd_opt(boundary.year(), boundary.month(), 1)
                .ok_or("boundary month")?;
            let midnight = first.and_hms_opt(0, 0, 0).ok_or("midnight")?;
            for week_start in [0usize, 6] {
                let cells =
                    buildCalendarCells(first.year(), first.month(), "", "", "", "", week_start);
                let time_cells = datetimepicker::buildCalendarCells(
                    first.year(),
                    first.month(),
                    "",
                    "",
                    "",
                    "",
                    week_start,
                );
                assert_eq!(cells.len(), 42);
                assert_eq!(time_cells.len(), 42);
                let offset = (i64::from(first.weekday().num_days_from_sunday()) + 7
                    - i64::try_from(week_start).map_err(|_| "week start")?)
                    % 7;
                let props = DatePickerProps {
                    week_starts_on: week_start,
                    ..Default::default()
                };
                let time_props = datetimepicker::DateTimePickerProps {
                    week_starts_on: week_start,
                    ..Default::default()
                };
                for ((cell, time_cell), index) in cells.iter().zip(&time_cells).zip(0i64..) {
                    let expected = first.checked_add_signed(Duration::days(index - offset));
                    let index = usize::try_from(index).map_err(|_| "cell index")?;
                    assert_eq!(dayCellDate(&props, index, first), expected);
                    assert_eq!(
                        datetimepicker::dayCellDate(&time_props, index, midnight),
                        expected
                    );
                    if let Some(date) = expected {
                        let value = isoDateString(date);
                        assert_eq!(cell.value, value);
                        assert_eq!(time_cell.value, format!("{value}T12:00"));
                        assert_eq!(cell.label, date.day().to_string());
                        assert_eq!(time_cell.label, cell.label);
                        assert!(!cell.disabled && !time_cell.disabled);
                    } else {
                        assert!(
                            cell.value.is_empty()
                                && cell.label.is_empty()
                                && cell.aria_label.is_empty()
                                && cell.disabled
                        );
                        assert!(
                            time_cell.value.is_empty()
                                && time_cell.label.is_empty()
                                && time_cell.aria_label.is_empty()
                                && time_cell.disabled
                        );
                    }
                }
            }
            for options in [
                buildMonthOptions(first.year(), "", "", &monthNames()),
                datetimepicker::buildMonthOptions(first.year(), "", "", &monthNames()),
            ] {
                assert_eq!(options.len(), 12);
                assert!(options.iter().all(|option| !option.disabled));
            }
        }
        for year in [i32::MIN, i32::MAX] {
            let cells = buildCalendarCells(year, 1, "", "", "", "", 0);
            let time_cells = datetimepicker::buildCalendarCells(year, 1, "", "", "", "", 0);
            assert_eq!(cells.len(), 42);
            assert_eq!(time_cells.len(), 42);
            assert!(
                cells
                    .iter()
                    .all(|cell| cell.disabled && cell.value.is_empty() && cell.label.is_empty())
            );
            assert!(
                time_cells
                    .iter()
                    .all(|cell| cell.disabled && cell.value.is_empty() && cell.label.is_empty())
            );
            assert!(
                buildMonthOptions(year, "", "", &monthNames())
                    .iter()
                    .all(|option| option.disabled)
            );
            assert!(
                datetimepicker::buildMonthOptions(year, "", "", &monthNames())
                    .iter()
                    .all(|option| option.disabled)
            );
        }
        Ok(())
    }

    /// Asserts contains in rendered HTML, reporting the output on failure.
    fn assert_contains(html: &str, expected: &str) {
        assert!(html.contains(expected), "missing `{expected}` in `{html}`");
    }

    #[test]
    /// Verifies helpers build ids signals and calendar labels.
    fn helpers_build_ids_signals_and_calendar_labels() {
        let props = DatePickerProps::default().with_name("starts on");
        assert_eq!(sanitizeDOMID(" starts on! ", "datepicker"), "starts-on");
        assert_eq!(sanitizeDOMID("!!!", "datepicker"), "datepicker");
        assert_eq!(sanitizeSignalBase("123.start", "dp"), "dp_dp_123_start");
        assert_eq!(props.control_id(), "starts-on");
        assert_eq!(props.hidden_input_id(), "starts-on-value");
        assert_eq!(props.popover_id(), "starts-on-calendar");
        assert_eq!(props.signal_base(), "dp_starts_on");
        assert_eq!(props.open_signal(), "dp_starts_on_open");
        assert_eq!(props.value_signal(), "dp_starts_on_value");
        assert!(buildSignals(&props).contains("\"dp_starts_on_open\":false"));
        assert_eq!(
            dayLabelExpr(&props, 3),
            "(($dp_starts_on_cells[3] || {}).label || '')"
        );
        assert_eq!(
            parseISODate("2026-04-30").map(isoDateString),
            Some("2026-04-30".to_string())
        );
        assert_eq!(parseISODate("not-a-date"), None);
        assert_eq!(formatDisplayValue("2026-04-30"), "April 30, 2026");
        assert_eq!(formatDisplayValue(""), "");
        assert_eq!(formatMonthYearValue(2026, 4), "April 2026");
        assert_eq!(
            applyPattern(
                "{month}/{day}/{year}",
                &[
                    ("month", "04".to_string()),
                    ("day", "30".to_string()),
                    ("year", "2026".to_string()),
                ]
            ),
            "04/30/2026"
        );
        let today = parseISODate("2026-04-30");
        assert_eq!(
            today.map(|date| viewDateForValue("", "2026-05-01", "", date)),
            parseISODate("2026-05-01")
        );
        assert_eq!(
            today.map(|date| viewDateForValue("", "2026-04-01", "", date)),
            parseISODate("2026-04-30")
        );
        assert_eq!(
            today.map(|date| viewDateForValue("", "", "2026-04-01", date)),
            parseISODate("2026-04-01")
        );
        assert!(!canShiftMonth(2026, 4, -1, "2026-04-01", ""));
        assert!(!canShiftMonth(2026, 4, 1, "", "2026-04-30"));
        assert!(canShiftMonth(2026, 4, 0, "2026-04-01", "2026-04-30"));
        let month_options = buildMonthOptions(2026, "2026-04-01", "2026-04-30", &monthNames());
        assert!(
            month_options
                .iter()
                .any(|option| option.label == "March" && option.disabled)
        );
        assert!(
            month_options
                .iter()
                .any(|option| option.label == "April" && !option.disabled)
        );
        let cells = buildCalendarCells(
            2026,
            4,
            "2026-04-30",
            "2026-04-30",
            "2026-04-01",
            "2026-04-30",
            0,
        );
        assert_eq!(cells.len(), 42);
        assert!(
            cells
                .iter()
                .any(|cell| cell.value == "2026-04-30" && cell.state.selected && cell.state.today)
        );
        assert!(
            cells
                .iter()
                .any(|cell| cell.value == "2026-03-31" && cell.disabled)
        );
        let bounded = DatePickerProps::default()
            .with_value("")
            .with_attribute("id", "bounded");
        assert_eq!(
            yearBounds(
                &bounded,
                parseISODate("2026-04-30").unwrap_or(NaiveDate::MIN)
            ),
            (2016, 2036)
        );
        assert_eq!(
            yearBounds(
                &DatePickerProps::default().with_value("2026-04-30"),
                parseISODate("2026-04-30").unwrap_or(NaiveDate::MIN)
            ),
            (2016, 2036)
        );
        let min_bounded = DatePickerProps {
            min: "2024-01-01".to_string(),
            ..DatePickerProps::default().with_value("2026-04-30")
        };
        assert_eq!(
            yearBounds(
                &min_bounded,
                parseISODate("2026-04-30").unwrap_or(NaiveDate::MIN)
            ),
            (2024, 2036)
        );
        let max_bounded = DatePickerProps {
            max: "2026-12-31".to_string(),
            ..DatePickerProps::default()
        };
        assert_eq!(
            yearBounds(
                &max_bounded,
                parseISODate("2026-04-30").unwrap_or(NaiveDate::MIN)
            ),
            (1906, 2026)
        );
        let min_after_view = DatePickerProps {
            min: "2026-01-01".to_string(),
            ..DatePickerProps::default().with_value("2000-04-30")
        };
        assert_eq!(
            yearBounds(
                &min_after_view,
                parseISODate("2026-04-30").unwrap_or(NaiveDate::MIN)
            ),
            (2026, 2046)
        );
        let inverted_bounds = DatePickerProps {
            min: "2030-01-01".to_string(),
            max: "2020-12-31".to_string(),
            ..DatePickerProps::default()
        };
        assert_eq!(
            yearBounds(
                &inverted_bounds,
                parseISODate("2026-04-30").unwrap_or(NaiveDate::MIN)
            ),
            (2020, 2030)
        );
        assert!(
            yearSelectOptions(&bounded)
                .iter()
                .any(|option| option.value == "2026")
        );
        assert_eq!(monthSelectOptions().len(), 12);
        assert_eq!(
            dayCellLabel(&DatePickerProps::default().with_value("2026-04-30"), 3),
            "1"
        );
        assert_eq!(dayCellDate(&props, 42, NaiveDate::MIN), None);
        assert_eq!(jsStringLiteral("a'b"), "\"a'b\"");
        assert_eq!(
            datePickerStateJSPrelude(),
            "const pad = (value) => String(value).padStart(2, '0');"
        );
        assert_eq!(
            initialDisplayValue(&DatePickerProps::default().with_value("2026-04-30")),
            "April 30, 2026"
        );
        assert_eq!(
            resolvePlaceholder(&DatePickerProps::default()),
            "Select a date"
        );
        assert_eq!(weekdayNames(1)[0], "Mon");
        assert!(popoverStyleExpr(&props).contains("$dp_starts_on_popover_top"));

        let attr_id = DatePickerProps::default().with_attribute("id", "from-attrs");
        assert_eq!(attr_id.control_id(), "from-attrs");
        assert_eq!(DatePickerProps::default().control_id(), "datepicker");

        let mut success = DatePickerProps::default()
            .with_disabled(true)
            .with_read_only(true)
            .with_class("wrapper-extra")
            .with_attribute("data-testid", "date")
            .with_name("success date");
        success.feedback.success = true;
        assert!(success.build_wrapper_classes().contains("wrapper-extra"));
        assert!(success.build_display_classes().contains("border-success"));
        assert_eq!(
            success.attributes.get("data-testid").map(String::as_str),
            Some("date")
        );
        let output = DatePicker(&success).into_string();
        assert_contains(&output, r#"disabled"#);
        assert_contains(&output, r#"readonly"#);
    }

    #[test]
    /// Verifies datepicker renders datastar calendar and actions.
    fn datepicker_renders_datastar_calendar_and_actions() {
        let props = DatePickerProps::default()
            .with_name("starts on")
            .with_value("2026-04-30")
            .with_placeholder("Choose")
            .with_required(true)
            .with_error("Required");
        let output = DatePicker(&props).into_string();
        assert_contains(&output, r#"&quot;dp_starts_on_open&quot;:false"#);
        assert_contains(&output, r#"&quot;dp_starts_on_cells&quot;:["#);
        assert_contains(&output, r#"&quot;value&quot;:&quot;2026-04-30&quot;"#);
        assert_contains(&output, r#"&quot;selected&quot;:true"#);
        assert_contains(
            &output,
            r#"data-on:click__outside="$dp_starts_on_open = false""#,
        );
        assert_contains(&output, r#"data-attr:value="$dp_starts_on_display""#);
        assert_contains(&output, r#"data-bind="dp_starts_on_month""#);
        assert_contains(&output, r#"data-bind="dp_starts_on_year""#);
        assert_contains(
            &output,
            r#"data-attr:style="'top:' + $dp_starts_on_popover_top"#,
        );
        assert_contains(
            &output,
            r#"data-on:click="if (($dp_starts_on_cells[0] || {}).value) { $dp_starts_on_value = ($dp_starts_on_cells[0] || {}).value; $dp_starts_on_open = false }""#,
        );
        assert_contains(
            &output,
            r#"data-text="(($dp_starts_on_cells[0] || {}).label || '')""#,
        );
        assert_contains(&output, r#"id="starts-on-error""#);
        assert_contains(&output, "Required");
    }

    #[test]
    /// Verifies datepicker with label renders required and helper states.
    fn datepicker_with_label_renders_required_and_helper_states() {
        let props = DatePickerProps::default()
            .with_id("due")
            .with_required(true);
        let output = DatePickerWithLabel(&props, "Due date", "Pick one").into_string();
        assert_contains(&output, r#"<label for="due""#);
        assert_contains(&output, "Due date");
        assert_contains(&output, r#"aria-label="required""#);
        assert_contains(&output, "Pick one");

        let error_props = props.clone().with_error("Bad date");
        let error_output = DatePickerWithLabel(&error_props, "Due date", "Pick one").into_string();
        assert_contains(&error_output, "text-destructive");
        assert!(!error_output.contains("Pick one"));
    }
}
