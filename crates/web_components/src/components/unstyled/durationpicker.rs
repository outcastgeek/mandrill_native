//! Durationpicker markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use super::input::{InputFeedback, InputInteraction};
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use serde::Serialize;
use serde::ser::{SerializeMap, Serializer};
use std::collections::BTreeMap;
use std::fmt::Write as _;

/// Ordered map of named HTML attributes available to component renderers.
type Attrs = BTreeMap<String, String>;
/// Default spacing between duration choices, measured in minutes.
const DEFAULT_STEP_MINUTES: i32 = 1;
/// Default upper bound for selectable durations, measured in minutes.
const DEFAULT_MAX_MINUTES: i32 = 0;
/// Conversion factor from hours to minutes.
const MINUTES_PER_HOUR: i32 = 60;
/// Conversion factor from days to minutes.
const MINUTES_PER_DAY: i32 = 24 * MINUTES_PER_HOUR;
/// Conversion factor from weeks to minutes.
const MINUTES_PER_WEEK: i32 = 7 * MINUTES_PER_DAY;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing parsed duration in component rendering.
pub struct ParsedDuration {
    /// Minutes used when rendering this component.
    pub minutes: i32,
    /// Whether to enable valid for this component.
    pub valid: bool,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing duration parts in component rendering.
pub struct DurationParts {
    /// Weeks used when rendering this component.
    pub weeks: i32,
    /// Days used when rendering this component.
    pub days: i32,
    /// Hours used when rendering this component.
    pub hours: i32,
    /// Minutes used when rendering this component.
    pub minutes: i32,
}

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "durationpicker",
        name: "DurationPicker",
    },
    ComponentInfo {
        family: "unstyled",
        module: "durationpicker",
        name: "DurationPickerWithLabel",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering duration picker markup.
pub struct DurationPickerProps {
    /// Name used to identify this value in forms or component state.
    pub name: String,
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Prompt displayed while the input has no value.
    pub placeholder: String,
    /// Supporting text displayed with the field or control.
    pub helper_text: String,
    /// Current value used to render the component.
    pub value: String,
    /// Display value used when rendering this component.
    pub display_value: String,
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
    /// Minute increment offered by the time selector.
    pub step_minutes: i32,
    /// Upper limit for minutes.
    pub max_minutes: i32,
    /// Ordered presets rendered by this component.
    pub presets: Vec<i32>,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the display element.
    pub display_class: String,
    /// Additional CSS classes for the popover element.
    pub popover_class: String,
    /// Additional CSS classes for the select element.
    pub select_class: String,
    /// Additional CSS classes for the preset element.
    pub preset_class: String,
    /// Additional CSS classes for the clear button element.
    pub clear_button_class: String,
    /// Additional CSS classes for the trigger button element.
    pub trigger_button_class: String,
    /// Additional CSS classes for the section label element.
    pub section_label_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: Attrs,
    /// Accessible name supplied to assistive technology.
    pub aria_label: String,
    /// IDs of elements that provide an accessible description.
    pub aria_described_by: String,
    /// Whether assistive technology should treat the field value as invalid.
    pub aria_invalid: bool,
}

impl Default for DurationPickerProps {
    /// Creates the initial property values with `size = shared::SIZE_MD`, `full_width = false`, `step_minutes = 1`, `max_minutes = 0`, `aria_invalid = false`.
    fn default() -> Self {
        Self {
            name: String::new(),
            id: String::new(),
            placeholder: String::new(),
            helper_text: String::new(),
            value: String::new(),
            display_value: String::new(),
            size: shared::SIZE_MD,
            interaction: InputInteraction::default(),
            feedback: InputFeedback::default(),
            error_message: String::new(),
            full_width: false,
            step_minutes: 1,
            max_minutes: 0,
            presets: vec![15, 30, 60, 120, 240, 1440, 4320, 10080, 20160],
            class: String::new(),
            display_class: String::new(),
            popover_class: String::new(),
            select_class: String::new(),
            preset_class: String::new(),
            clear_button_class: String::new(),
            trigger_button_class: String::new(),
            section_label_class: String::new(),
            attributes: Attrs::new(),
            aria_label: String::new(),
            aria_described_by: String::new(),
            aria_invalid: false,
        }
    }
}

impl DurationPickerProps {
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
    /// Sets `display_value` and returns the updated properties.
    pub fn with_display_value(mut self, value: impl Into<String>) -> Self {
        self.display_value = value.into();
        self
    }
    #[must_use]
    /// Sets `helper_text` and returns the updated properties. Supporting text displayed with the field or control.
    pub fn with_helper_text(mut self, value: impl Into<String>) -> Self {
        self.helper_text = value.into();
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
    /// Sets `max_minutes` and returns the updated properties.
    pub const fn with_max_minutes(mut self, value: i32) -> Self {
        self.max_minutes = value;
        self
    }
    #[must_use]
    /// Sets `presets` and returns the updated properties.
    pub fn with_presets(mut self, values: Vec<i32>) -> Self {
        self.presets = values;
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
    /// Computes attr string for the component's markup or client-side bindings.
    pub fn attr_string(&self, key: &str) -> String {
        self.attributes
            .get(key)
            .map_or_else(String::new, |value| value.trim().to_string())
    }

    #[must_use]
    /// Computes control id for the component's markup or client-side bindings.
    pub fn control_id(&self) -> String {
        if !self.id.is_empty() {
            self.id.clone()
        } else if !self.attr_string("id").is_empty() {
            self.attr_string("id")
        } else if !self.name.is_empty() {
            sanitizeDOMID(&self.name)
        } else {
            "durationpicker".to_string()
        }
    }

    #[must_use]
    /// Computes hidden input id for the component's markup or client-side bindings.
    pub fn hidden_input_id(&self) -> String {
        format!("{}-value", self.control_id())
    }
    #[must_use]
    /// Computes editor input id for the component's markup or client-side bindings.
    pub fn editor_input_id(&self) -> String {
        format!("{}-editor", self.control_id())
    }
    #[must_use]
    /// Computes hours select id for the component's markup or client-side bindings.
    pub fn hours_select_id(&self) -> String {
        format!("{}-hours", self.control_id())
    }
    #[must_use]
    /// Computes weeks input id for the component's markup or client-side bindings.
    pub fn weeks_input_id(&self) -> String {
        format!("{}-weeks", self.control_id())
    }
    #[must_use]
    /// Computes days input id for the component's markup or client-side bindings.
    pub fn days_input_id(&self) -> String {
        format!("{}-days", self.control_id())
    }
    #[must_use]
    /// Computes minutes select id for the component's markup or client-side bindings.
    pub fn minutes_select_id(&self) -> String {
        format!("{}-minutes", self.control_id())
    }
    #[must_use]
    /// Computes helper id for the component's markup or client-side bindings.
    pub fn helper_id(&self) -> String {
        format!("{}-help", self.control_id())
    }
    #[must_use]
    /// Computes popover id for the component's markup or client-side bindings.
    pub fn popover_id(&self) -> String {
        format!("{}-popover", self.control_id())
    }
    #[must_use]
    /// Computes summary id for the component's markup or client-side bindings.
    pub fn summary_id(&self) -> String {
        format!("{}-summary", self.control_id())
    }
    #[must_use]
    /// Computes error id for the component's markup or client-side bindings.
    pub fn error_id(&self) -> String {
        format!("{}-error", self.control_id())
    }
    #[must_use]
    /// Computes text field name for the component's markup or client-side bindings.
    pub fn text_field_name(&self) -> String {
        if self.name.is_empty() {
            String::new()
        } else {
            format!("{}_text", self.name)
        }
    }
    #[must_use]
    /// Computes weeks field name for the component's markup or client-side bindings.
    pub fn weeks_field_name(&self) -> String {
        if self.name.is_empty() {
            String::new()
        } else {
            format!("{}_weeks", self.name)
        }
    }
    #[must_use]
    /// Computes days field name for the component's markup or client-side bindings.
    pub fn days_field_name(&self) -> String {
        if self.name.is_empty() {
            String::new()
        } else {
            format!("{}_days", self.name)
        }
    }
    #[must_use]
    /// Computes hours field name for the component's markup or client-side bindings.
    pub fn hours_field_name(&self) -> String {
        if self.name.is_empty() {
            String::new()
        } else {
            format!("{}_hours", self.name)
        }
    }
    #[must_use]
    /// Computes minutes field name for the component's markup or client-side bindings.
    pub fn minutes_field_name(&self) -> String {
        if self.name.is_empty() {
            String::new()
        } else {
            format!("{}_minutes", self.name)
        }
    }
    #[must_use]
    /// Computes signal base for the component's markup or client-side bindings.
    pub fn signal_base(&self) -> String {
        sanitizeSignalBase(&self.control_id())
    }
    #[must_use]
    /// Computes total signal for the component's markup or client-side bindings.
    pub fn total_signal(&self) -> String {
        format!("{}_total", self.signal_base())
    }
    #[must_use]
    /// Computes display signal for the component's markup or client-side bindings.
    pub fn display_signal(&self) -> String {
        format!("{}_display", self.signal_base())
    }
    #[must_use]
    /// Computes summary signal for the component's markup or client-side bindings.
    pub fn summary_signal(&self) -> String {
        format!("{}_summary", self.signal_base())
    }
    #[must_use]
    /// Computes error signal for the component's markup or client-side bindings.
    pub fn error_signal(&self) -> String {
        format!("{}_error", self.signal_base())
    }
    #[must_use]
    /// Computes open signal for the component's markup or client-side bindings.
    pub fn open_signal(&self) -> String {
        format!("{}_open", self.signal_base())
    }
    #[must_use]
    /// Computes parts open signal for the component's markup or client-side bindings.
    pub fn parts_open_signal(&self) -> String {
        format!("{}_parts_open", self.signal_base())
    }
    #[must_use]
    /// Computes weeks signal for the component's markup or client-side bindings.
    pub fn weeks_signal(&self) -> String {
        format!("{}_weeks", self.signal_base())
    }
    #[must_use]
    /// Computes days signal for the component's markup or client-side bindings.
    pub fn days_signal(&self) -> String {
        format!("{}_days", self.signal_base())
    }
    #[must_use]
    /// Computes hours signal for the component's markup or client-side bindings.
    pub fn hours_signal(&self) -> String {
        format!("{}_hours", self.signal_base())
    }
    #[must_use]
    /// Computes minutes signal for the component's markup or client-side bindings.
    pub fn minutes_signal(&self) -> String {
        format!("{}_minutes", self.signal_base())
    }
    #[must_use]
    /// Computes no duration signal for the component's markup or client-side bindings.
    pub fn no_duration_signal(&self) -> String {
        format!("{}_no_duration", self.signal_base())
    }
    #[must_use]
    /// Computes done editing signal for the component's markup or client-side bindings.
    pub fn done_editing_signal(&self) -> String {
        format!("{}_done_editing", self.signal_base())
    }
    #[must_use]
    /// Computes edit parts signal for the component's markup or client-side bindings.
    pub fn edit_parts_signal(&self) -> String {
        format!("{}_edit_parts", self.signal_base())
    }
    #[must_use]
    /// Computes popover top signal for the component's markup or client-side bindings.
    pub fn popover_top_signal(&self) -> String {
        format!("{}_popover_top", self.signal_base())
    }
    #[must_use]
    /// Computes popover left signal for the component's markup or client-side bindings.
    pub fn popover_left_signal(&self) -> String {
        format!("{}_popover_left", self.signal_base())
    }

    #[must_use]
    /// Computes wrapper classes from `full_width`, `class`.
    pub fn build_wrapper_classes(&self) -> String {
        shared::build_classes(&[
            "relative space-y-1.5",
            if self.full_width { "w-full" } else { "" },
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Computes display classes from `size`, `feedback`, `display_class`.
    pub fn build_display_classes(&self) -> String {
        shared::build_classes(&[
            "flex w-full rounded-md border border-input bg-background pr-10 text-sm shadow-sm focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:cursor-not-allowed disabled:opacity-50",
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
            "absolute z-50 mt-2 w-[32rem] rounded-2xl border border-border bg-popover p-4 text-popover-foreground shadow-lg",
            self.popover_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes select classes from `select_class`.
    pub fn build_select_classes(&self) -> String {
        shared::build_classes(&[
            "h-10 rounded-md border border-input bg-background px-3 text-sm",
            self.select_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes section label classes from `section_label_class`.
    pub fn build_section_label_classes(&self) -> String {
        shared::build_classes(&[
            "text-xs font-semibold uppercase tracking-[0.12em] text-muted-foreground",
            self.section_label_class.as_str(),
        ])
    }

    #[must_use]
    /// Computes open expr for the component's markup or client-side bindings.
    pub fn open_expr(&self) -> String {
        format!("${} = true", self.open_signal())
    }
    #[must_use]
    /// Computes close expr for the component's markup or client-side bindings.
    pub fn close_expr(&self, commit: bool) -> String {
        if commit {
            format!(
                "${} = false; ${} = false",
                self.open_signal(),
                self.parts_open_signal()
            )
        } else {
            format!("${} = false", self.open_signal())
        }
    }
    #[must_use]
    /// Computes toggle open expr for the component's markup or client-side bindings.
    pub fn toggle_open_expr(&self) -> String {
        format!("${} = !${}", self.open_signal(), self.open_signal())
    }
    #[must_use]
    /// Computes apply expr for the component's markup or client-side bindings.
    pub fn apply_expr(&self) -> String {
        self.close_expr(true)
    }
    #[must_use]
    /// Computes clear expr for the component's markup or client-side bindings.
    pub fn clear_expr(&self) -> String {
        format!(
            "${0} = ''; ${1} = ''; ${2} = 0",
            self.display_signal(),
            self.summary_signal(),
            self.total_signal()
        )
    }
    #[must_use]
    /// Computes set total expr for the component's markup or client-side bindings.
    pub fn set_total_expr(&self, minutes: i32) -> String {
        format!(
            "const rawTotal = Number({minutes}); ${0} = rawTotal; ${1} = String(rawTotal);",
            self.total_signal(),
            self.display_signal()
        )
    }
    #[must_use]
    /// Computes part input expr for the component's markup or client-side bindings.
    pub fn part_input_expr(&self) -> String {
        format!(
            "const weeks = Number(${0} || 0); const days = Number(${1} || 0); const hours = Number(${2} || 0); const minutes = Number(${3} || 0); ${4} = weeks * 10080 + days * 1440 + hours * 60 + minutes;",
            self.weeks_signal(),
            self.days_signal(),
            self.hours_signal(),
            self.minutes_signal(),
            self.total_signal()
        )
    }
}

#[must_use]
/// Sanitize domid for the component's rendered output.
pub fn sanitizeDOMID(value: &str) -> String {
    super::datepicker::sanitizeDOMID(value, "durationpicker")
}

#[must_use]
/// Sanitize signal base for the component's rendered output.
pub fn sanitizeSignalBase(value: &str) -> String {
    let mut id = sanitizeDOMID(value).replace(['-', '.'], "_");
    if id
        .as_bytes()
        .first()
        .is_some_and(|byte| !byte.is_ascii_alphabetic() && *byte != b'_')
    {
        id = format!("du_{id}");
    }
    format!("du_{id}")
}

#[must_use]
/// Parse duration for the component's rendered output.
pub fn parseDuration(value: &str) -> ParsedDuration {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return ParsedDuration {
            minutes: 0,
            valid: false,
        };
    }
    let lower = trimmed.to_lowercase();
    if let Ok(numeric) = lower.parse::<i32>() {
        return ParsedDuration {
            minutes: numeric,
            valid: true,
        };
    }
    if let Some(total) = parse_iso_duration(&lower) {
        return ParsedDuration {
            minutes: total,
            valid: total > 0,
        };
    }
    if let Some(total) = parse_colon_duration(&lower) {
        return ParsedDuration {
            minutes: total,
            valid: true,
        };
    }
    if let Some(total) = parse_compact_hour_minute(&lower) {
        return ParsedDuration {
            minutes: total,
            valid: true,
        };
    }
    parseTokenizedDuration(&lower)
}

/// Parse iso duration for the component's rendered output.
fn parse_iso_duration(value: &str) -> Option<i32> {
    let rest = value.strip_prefix('p')?;
    if rest.is_empty() {
        return None;
    }
    let mut total = 0_i32;
    let mut number = String::new();
    let mut in_time = false;
    let mut saw_unit = false;
    for ch in rest.chars() {
        if ch == 't' {
            if in_time || !number.is_empty() {
                return None;
            }
            in_time = true;
        } else if ch.is_ascii_digit() {
            number.push(ch);
        } else {
            let value = number.parse::<i32>().ok()?;
            let multiplier = match ch {
                'w' if !in_time => MINUTES_PER_WEEK,
                'd' if !in_time => MINUTES_PER_DAY,
                'h' if in_time => MINUTES_PER_HOUR,
                'm' if in_time => 1,
                _ => return None,
            };
            total = total.checked_add(value.checked_mul(multiplier)?)?;
            number.clear();
            saw_unit = true;
        }
    }
    if !number.is_empty() || !saw_unit {
        None
    } else {
        Some(total)
    }
}

/// Parse colon duration for the component's rendered output.
fn parse_colon_duration(value: &str) -> Option<i32> {
    let (hours, minutes) = value.split_once(':')?;
    if hours.is_empty()
        || hours.len() > 4
        || minutes.len() != 2
        || !hours.chars().all(|ch| ch.is_ascii_digit())
        || !minutes.chars().all(|ch| ch.is_ascii_digit())
    {
        return None;
    }
    let hours = parseInt(hours);
    let minutes = parseInt(minutes);
    if minutes >= MINUTES_PER_HOUR {
        return None;
    }
    hours.checked_mul(MINUTES_PER_HOUR)?.checked_add(minutes)
}

/// Parse compact hour minute for the component's rendered output.
fn parse_compact_hour_minute(value: &str) -> Option<i32> {
    let (hours, minutes) = value.split_once('h')?;
    let hours = hours.trim();
    let minutes = minutes.trim();
    if hours.is_empty()
        || minutes.is_empty()
        || minutes.len() > 2
        || !hours.chars().all(|ch| ch.is_ascii_digit())
        || !minutes.chars().all(|ch| ch.is_ascii_digit())
    {
        return None;
    }
    let hours = hours.parse::<i32>().ok()?;
    let minutes = minutes.parse::<i32>().ok()?;
    if minutes >= MINUTES_PER_HOUR {
        return None;
    }
    hours.checked_mul(MINUTES_PER_HOUR)?.checked_add(minutes)
}

#[must_use]
/// Parse tokenized duration for the component's rendered output.
pub fn parseTokenizedDuration(value: &str) -> ParsedDuration {
    let mut total = 0_i32;
    let mut last_end = 0;
    let mut found = false;
    let mut characters = value.char_indices().peekable();

    while let Some((start, ch)) = characters.next() {
        if !ch.is_ascii_digit() {
            continue;
        }
        if !value
            .get(last_end..start)
            .is_some_and(validDurationSeparator)
        {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        }

        let number_start = start;
        let mut number_end = start + ch.len_utf8();
        let mut seen_dot = false;
        while let Some((idx, ch)) = characters.peek().copied() {
            if ch.is_ascii_digit() || (ch == '.' && !seen_dot) {
                seen_dot |= ch == '.';
                number_end = idx + ch.len_utf8();
                let _ = characters.next();
            } else {
                break;
            }
        }
        while characters.peek().is_some_and(|(_, ch)| ch.is_whitespace()) {
            let _ = characters.next();
        }
        let Some((unit_start, unit_char)) = characters.next().filter(|(_, ch)| ch.is_alphabetic())
        else {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        };
        let mut unit_end = unit_start + unit_char.len_utf8();
        while let Some((idx, ch)) = characters
            .peek()
            .copied()
            .filter(|(_, ch)| ch.is_alphabetic())
        {
            unit_end = idx + ch.len_utf8();
            let _ = characters.next();
        }
        let (Some(number_value), Some(unit_value)) = (
            value.get(number_start..number_end),
            value.get(unit_start..unit_end),
        ) else {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        };
        let Some(unit_minutes) = durationUnitMinutes(unit_value) else {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        };
        let Ok(numeric) = number_value.parse::<f64>() else {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        };
        let minutes = (numeric * unit_minutes).round();
        if !minutes.is_finite() || minutes < 0.0 || minutes > f64::from(i32::MAX) {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        }
        let Some(updated) = std::time::Duration::try_from_secs_f64(minutes)
            .ok()
            .and_then(|integral| i32::try_from(integral.as_secs()).ok())
            .and_then(|minutes| total.checked_add(minutes))
        else {
            return ParsedDuration {
                minutes: 0,
                valid: false,
            };
        };
        total = updated;
        last_end = unit_end;
        found = true;
    }

    if !found || !value.get(last_end..).is_some_and(validDurationSeparator) {
        return ParsedDuration {
            minutes: 0,
            valid: false,
        };
    }
    ParsedDuration {
        minutes: total,
        valid: total > 0,
    }
}

#[must_use]
/// Computes valid duration separator for the component's markup or client-side bindings.
pub fn validDurationSeparator(segment: &str) -> bool {
    if segment.trim().is_empty() {
        return true;
    }
    let mut cleaned = segment.to_lowercase();
    for token in [",", "+", ";", "/", "and", "et", "y", "e"] {
        cleaned = cleaned.replace(token, "");
    }
    cleaned.trim().is_empty()
}

#[must_use]
/// Computes duration unit minutes for the component's markup or client-side bindings.
pub fn durationUnitMinutes(unit: &str) -> Option<f64> {
    match unit.trim().trim_end_matches('.').to_lowercase().as_str() {
        "w" | "wk" | "wks" | "week" | "weeks" | "sem" | "sems" | "semaine" | "semaines"
        | "semana" | "semanas" => Some(f64::from(MINUTES_PER_WEEK)),
        "d" | "day" | "days" | "jour" | "jours" | "dia" | "dias" | "día" | "días" => {
            Some(f64::from(MINUTES_PER_DAY))
        }
        "h" | "hr" | "hrs" | "hour" | "hours" | "heure" | "heures" | "hora" | "horas" => {
            Some(f64::from(MINUTES_PER_HOUR))
        }
        "m" | "min" | "mins" | "minute" | "minutes" | "minuto" | "minutos" => Some(1.0),
        _ => None,
    }
}

#[must_use]
/// Parse int for the component's rendered output.
pub fn parseInt(value: &str) -> i32 {
    value.trim().parse::<i32>().unwrap_or(0)
}

#[must_use]
/// Computes breakdown duration for the component's markup or client-side bindings.
pub const fn breakdownDuration(totalMinutes: i32) -> DurationParts {
    if totalMinutes <= 0 {
        return DurationParts {
            weeks: 0,
            days: 0,
            hours: 0,
            minutes: 0,
        };
    }
    let weeks = totalMinutes / MINUTES_PER_WEEK;
    let remainder = totalMinutes % MINUTES_PER_WEEK;
    let days = remainder / MINUTES_PER_DAY;
    let remainder = remainder % MINUTES_PER_DAY;
    let hours = remainder / MINUTES_PER_HOUR;
    let minutes = remainder % MINUTES_PER_HOUR;
    DurationParts {
        weeks,
        days,
        hours,
        minutes,
    }
}

#[must_use]
/// Normalize minutes for the component's rendered output.
pub fn normalizeMinutes(minutes: i32, maxMinutes: i32) -> (String, i32, bool) {
    if minutes <= 0 {
        return (String::new(), 0, true);
    }
    if maxMinutes > 0 && minutes > maxMinutes {
        return (String::new(), 0, false);
    }
    (minutes.to_string(), minutes, true)
}

#[must_use]
/// Renders parse duration minutes markup.
pub fn ParseDurationMinutes(value: &str) -> Option<i32> {
    let parsed = parseDuration(value);
    parsed.valid.then_some(parsed.minutes)
}

#[must_use]
/// Renders normalize duration value markup.
pub fn NormalizeDurationValue(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Some(String::new());
    }
    let minutes = ParseDurationMinutes(trimmed)?;
    let (canonical, _, ok) = normalizeMinutes(minutes, DEFAULT_MAX_MINUTES);
    ok.then_some(canonical)
}

#[must_use]
/// Renders canonical minutes from parts markup.
pub fn CanonicalMinutesFromParts(
    hoursValue: &str,
    minutesValue: &str,
    stepMinutes: i32,
    maxMinutes: i32,
) -> Option<(String, i32)> {
    CanonicalMinutesFromStructuredParts("", "", hoursValue, minutesValue, stepMinutes, maxMinutes)
}

#[must_use]
/// Renders canonical minutes from structured parts markup.
pub fn CanonicalMinutesFromStructuredParts(
    weeksValue: &str,
    daysValue: &str,
    hoursValue: &str,
    minutesValue: &str,
    stepMinutes: i32,
    maxMinutes: i32,
) -> Option<(String, i32)> {
    let weeks_trimmed = weeksValue.trim();
    let days_trimmed = daysValue.trim();
    let hours_trimmed = hoursValue.trim();
    let minutes_trimmed = minutesValue.trim();
    if weeks_trimmed.is_empty()
        && days_trimmed.is_empty()
        && hours_trimmed.is_empty()
        && minutes_trimmed.is_empty()
    {
        return Some((String::new(), 0));
    }
    let weeks = defaultIfBlank(weeks_trimmed, "0").parse::<i32>().ok()?;
    let days = defaultIfBlank(days_trimmed, "0").parse::<i32>().ok()?;
    let hours = defaultIfBlank(hours_trimmed, "0").parse::<i32>().ok()?;
    let minutes = defaultIfBlank(minutes_trimmed, "0").parse::<i32>().ok()?;
    if weeks < 0 || days < 0 || hours < 0 || !(0..MINUTES_PER_HOUR).contains(&minutes) {
        return None;
    }
    let step = if stepMinutes <= 0 {
        DEFAULT_STEP_MINUTES
    } else {
        stepMinutes
    };
    if minutes % step != 0 {
        return None;
    }
    let total = weeks
        .checked_mul(MINUTES_PER_WEEK)?
        .checked_add(days.checked_mul(MINUTES_PER_DAY)?)?
        .checked_add(hours.checked_mul(MINUTES_PER_HOUR)?)?
        .checked_add(minutes)?;
    let (canonical, normalized, ok) = normalizeMinutes(total, maxMinutes);
    ok.then_some((canonical, normalized))
}

#[must_use]
/// Computes default if blank for the component's markup or client-side bindings.
pub fn defaultIfBlank(value: &str, fallback: &str) -> String {
    if value.trim().is_empty() {
        fallback.to_string()
    } else {
        value.to_string()
    }
}

#[must_use]
/// Computes localized duration parts for the component's markup or client-side bindings.
pub fn localizedDurationParts(minutes: i32) -> Vec<String> {
    if minutes <= 0 {
        return Vec::new();
    }
    let parts = breakdownDuration(minutes);
    let mut output = Vec::new();
    let mut append = |value: i32, singular: &str, plural: &str| {
        if value > 0 {
            output.push(format!(
                "{value} {}",
                if value == 1 { singular } else { plural }
            ));
        }
    };
    append(parts.weeks, "week", "weeks");
    append(parts.days, "day", "days");
    append(parts.hours, "hour", "hours");
    append(parts.minutes, "minute", "minutes");
    output
}

#[must_use]
/// Computes localized duration joiner for the component's markup or client-side bindings.
pub const fn localizedDurationJoiner() -> &'static str {
    " "
}

/// Formats positive `minutes` into long human-readable form (e.g. `1 hour 30 minutes`) in one `String`.
fn format_duration_minutes(minutes: i32) -> String {
    if minutes <= 0 {
        return String::new();
    }
    let parts = breakdownDuration(minutes);
    let mut output = String::with_capacity(32);
    let mut push_part = |value: i32, singular: &str, plural: &str| {
        if value > 0 {
            if !output.is_empty() {
                output.push(' ');
            }
            let _ = write!(
                output,
                "{value} {}",
                if value == 1 { singular } else { plural }
            );
        }
    };
    push_part(parts.weeks, "week", "weeks");
    push_part(parts.days, "day", "days");
    push_part(parts.hours, "hour", "hours");
    push_part(parts.minutes, "minute", "minutes");
    output
}

/// Formats positive `minutes` compactly (e.g. `1h 30m`) directly into a `fmt::Write` sink.
fn display_compact_minutes(minutes: i32) -> impl std::fmt::Display {
    std::fmt::from_fn(move |output| {
        if minutes <= 0 {
            return Ok(());
        }
        let parts = breakdownDuration(minutes);
        let mut need_space = false;
        let mut write_unit = |value: i32, suffix: char| -> std::fmt::Result {
            if value > 0 {
                if need_space {
                    output.write_char(' ')?;
                }
                write!(output, "{value}{suffix}")?;
                need_space = true;
            }
            Ok(())
        };
        write_unit(parts.weeks, 'w')?;
        write_unit(parts.days, 'd')?;
        write_unit(parts.hours, 'h')?;
        write_unit(parts.minutes, 'm')
    })
}

#[must_use]
/// Renders format duration markup.
pub fn FormatDuration(value: &str) -> String {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Some(minutes) = ParseDurationMinutes(trimmed) else {
        return trimmed.to_string();
    };
    format_duration_minutes(minutes)
}

#[must_use]
/// Renders format compact duration markup.
pub fn FormatCompactDuration(value: &str) -> String {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let Some(minutes) = ParseDurationMinutes(trimmed) else {
        return trimmed.to_string();
    };
    if minutes <= 0 {
        return String::new();
    }
    let mut output = String::with_capacity(16);
    let _ = write!(output, "{}", display_compact_minutes(minutes));
    output
}

#[must_use]
/// Returns placeholder for the current component configuration.
pub fn resolvePlaceholder(props: &DurationPickerProps) -> String {
    if props.placeholder.trim().is_empty() {
        "Enter duration".to_string()
    } else {
        props.placeholder.clone()
    }
}

#[must_use]
/// Returns helper text for the current component configuration.
pub fn resolveHelperText(props: &DurationPickerProps) -> String {
    if props.helper_text.trim().is_empty() {
        "Examples: 90m, 1h 30m, 2 days".to_string()
    } else {
        props.helper_text.clone()
    }
}

#[must_use]
/// Returns invalid text for the current component configuration.
pub const fn resolveInvalidText() -> &'static str {
    "Enter a valid duration"
}

#[must_use]
/// Computes initial duration minutes for the component's markup or client-side bindings.
pub fn initialDurationMinutes(props: &DurationPickerProps) -> i32 {
    let Some(minutes) = ParseDurationMinutes(&props.value) else {
        return 0;
    };
    let (_, normalized, ok) = normalizeMinutes(minutes, props.max_minutes);
    if ok { normalized } else { 0 }
}

#[must_use]
/// Computes initial hidden value for the component's markup or client-side bindings.
pub fn initialHiddenValue(props: &DurationPickerProps) -> String {
    NormalizeDurationValue(&props.value).unwrap_or_else(|| props.value.trim().to_string())
}

#[must_use]
/// Computes initial display value for the component's markup or client-side bindings.
pub fn initialDisplayValue(props: &DurationPickerProps) -> String {
    if props.display_value.trim().is_empty() {
        let formatted = FormatDuration(&props.value);
        if formatted.trim().is_empty() {
            props.value.trim().to_string()
        } else {
            formatted
        }
    } else {
        props.display_value.trim().to_string()
    }
}

#[must_use]
/// Computes js string literal for the component's markup or client-side bindings.
pub fn jsStringLiteral(value: &str) -> String {
    serde_json::to_string(value).unwrap_or_default()
}

#[must_use]
/// Computes js duration parser expr for the component's markup or client-side bindings.
pub fn jsDurationParserExpr(valueExpr: &str) -> String {
    format!(
        "(() => {{ const rawValue = String({valueExpr} ?? '').trim().toLowerCase(); if (rawValue === '') {{ return {{ ok: true, total: 0 }}; }} /* duration parser */ }})()"
    )
}

#[must_use]
/// Computes duration summary expr for the component's markup or client-side bindings.
pub fn durationSummaryExpr(props: &DurationPickerProps, totalExpr: &str) -> String {
    format!(
        "(() => {{ const resolvedTotal = Number({totalExpr}) || 0; return resolvedTotal <= 0 ? '' : String(resolvedTotal) + ' minutes'; /* {} */ }})()",
        props.summary_signal()
    )
}

#[must_use]
/// Computes max for the component's markup or client-side bindings.
pub const fn max(a: i32, b: i32) -> i32 {
    if a > b { a } else { b }
}

/// Writes one `{base}_{suffix}` entry reusing `key` buffer without per-key heap allocation.
fn write_signal_entry<M: SerializeMap, V: Serialize + ?Sized>(
    map: &mut M,
    key: &mut String,
    prefix: usize,
    suffix: &str,
    value: &V,
) -> Result<(), M::Error> {
    key.truncate(prefix);
    key.push_str(suffix);
    map.serialize_entry(key.as_str(), value)
}

/// Direct-serialization payload for `DurationPicker` signals in alphabetical key order.
struct DurationSignalsPayload<'a> {
    base: &'a str,
    breakdown: DurationParts,
    display: &'a str,
    error: &'a str,
    max: i32,
    placeholder: &'a str,
    step: i32,
    summary: &'a str,
    total: i32,
}

impl Serialize for DurationSignalsPayload<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(27))?;
        let mut key = String::with_capacity(self.base.len() + 20);
        key.push_str(self.base);
        key.push('_');
        let prefix = key.len();
        write_signal_entry(&mut map, &mut key, prefix, "day_one", "day")?;
        write_signal_entry(&mut map, &mut key, prefix, "day_other", "days")?;
        write_signal_entry(&mut map, &mut key, prefix, "days", &self.breakdown.days)?;
        write_signal_entry(&mut map, &mut key, prefix, "display", self.display)?;
        write_signal_entry(&mut map, &mut key, prefix, "done_editing", "Done")?;
        write_signal_entry(&mut map, &mut key, prefix, "edit_parts", "Edit parts")?;
        write_signal_entry(&mut map, &mut key, prefix, "error", self.error)?;
        write_signal_entry(&mut map, &mut key, prefix, "hour_one", "hour")?;
        write_signal_entry(&mut map, &mut key, prefix, "hour_other", "hours")?;
        write_signal_entry(&mut map, &mut key, prefix, "hours", &self.breakdown.hours)?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "joiner",
            localizedDurationJoiner(),
        )?;
        write_signal_entry(&mut map, &mut key, prefix, "max", &self.max)?;
        write_signal_entry(&mut map, &mut key, prefix, "minute_one", "minute")?;
        write_signal_entry(&mut map, &mut key, prefix, "minute_other", "minutes")?;
        write_signal_entry(
            &mut map,
            &mut key,
            prefix,
            "minutes",
            &self.breakdown.minutes,
        )?;
        write_signal_entry(&mut map, &mut key, prefix, "no_duration", "No duration")?;
        write_signal_entry(&mut map, &mut key, prefix, "open", &false)?;
        write_signal_entry(&mut map, &mut key, prefix, "parts_open", &false)?;
        write_signal_entry(&mut map, &mut key, prefix, "placeholder", self.placeholder)?;
        write_signal_entry(&mut map, &mut key, prefix, "popover_left", &0_i32)?;
        write_signal_entry(&mut map, &mut key, prefix, "popover_top", &0_i32)?;
        write_signal_entry(&mut map, &mut key, prefix, "step", &self.step)?;
        write_signal_entry(&mut map, &mut key, prefix, "summary", self.summary)?;
        write_signal_entry(&mut map, &mut key, prefix, "total", &self.total)?;
        write_signal_entry(&mut map, &mut key, prefix, "week_one", "week")?;
        write_signal_entry(&mut map, &mut key, prefix, "week_other", "weeks")?;
        write_signal_entry(&mut map, &mut key, prefix, "weeks", &self.breakdown.weeks)?;
        map.end()
    }
}

/// Pre-computed duration context hoisted once per render to avoid re-parsing `props.value`.
struct DurationPickerContext {
    control_id: String,
    base: String,
    initial_minutes: i32,
    initial_hidden: String,
    initial_summary: String,
    initial_display: String,
}

impl DurationPickerContext {
    /// Builds the hoisted render context parsing `props.value` at most once.
    fn build(props: &DurationPickerProps) -> Self {
        let control_id = props.control_id();
        let base = sanitizeSignalBase(&control_id);
        let trimmed_value = props.value.trim();
        let parsed = if trimmed_value.is_empty() {
            None
        } else {
            ParseDurationMinutes(trimmed_value)
        };
        let initial_minutes = parsed.map_or(0, |minutes| {
            let (_, normalized, ok) = normalizeMinutes(minutes, props.max_minutes);
            if ok { normalized } else { 0 }
        });
        let initial_hidden = parsed.map_or_else(
            || trimmed_value.to_string(),
            |minutes| {
                if minutes <= 0 {
                    String::new()
                } else {
                    minutes.to_string()
                }
            },
        );
        let formatted = parsed.map_or_else(|| trimmed_value.to_string(), format_duration_minutes);
        let initial_summary = if formatted.trim().is_empty() {
            trimmed_value.to_string()
        } else {
            formatted
        };
        let trimmed_display = props.display_value.trim();
        let initial_display = if trimmed_display.is_empty() {
            initial_summary.clone()
        } else {
            trimmed_display.to_string()
        };
        Self {
            control_id,
            base,
            initial_minutes,
            initial_hidden,
            initial_summary,
            initial_display,
        }
    }
}

/// Serializes `DurationPicker` signals directly from hoisted context without a `serde_json::Map`.
fn build_signals_from_context(props: &DurationPickerProps, ctx: &DurationPickerContext) -> String {
    let placeholder = if props.placeholder.trim().is_empty() {
        "Enter duration"
    } else {
        props.placeholder.as_str()
    };
    let payload = DurationSignalsPayload {
        base: &ctx.base,
        breakdown: breakdownDuration(ctx.initial_minutes),
        display: &ctx.initial_display,
        error: props.error_message.trim(),
        max: props.max_minutes,
        placeholder,
        step: props.step_minutes,
        summary: &ctx.initial_summary,
        total: ctx.initial_minutes,
    };
    let mut buf = Vec::with_capacity(1024);
    if serde_json::to_writer(&mut buf, &payload).is_ok() {
        String::from_utf8(buf).unwrap_or_default()
    } else {
        String::new()
    }
}

#[must_use]
/// Computes build signals for the component's markup or client-side bindings.
pub fn buildSignals(props: &DurationPickerProps) -> String {
    let ctx = DurationPickerContext::build(props);
    build_signals_from_context(props, &ctx)
}

#[must_use]
/// Computes popover style expr for the component's markup or client-side bindings.
pub fn popoverStyleExpr(props: &DurationPickerProps) -> String {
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

/// Clock SVG displayed with the duration picker input.
const DURATION_CLOCK_ICON: maud::PreEscaped<&str> = maud::PreEscaped(
    "<svg class=\"h-4 w-4\" xmlns=\"http://www.w3.org/2000/svg\" fill=\"none\" viewBox=\"0 0 24 24\" stroke=\"currentColor\" stroke-width=\"1.8\"><circle cx=\"12\" cy=\"12\" r=\"9\"></circle><path stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M12 7v5l3 2\"></path></svg>",
);

/// Renders the duration-picker disclosure popover reusing the hoisted context and class strings.
fn render_duration_popover(
    props: &DurationPickerProps,
    ctx: &DurationPickerContext,
    display_classes: &str,
) -> Markup {
    let control_id = ctx.control_id.as_str();
    let base = ctx.base.as_str();
    let locked = props.interaction.disabled || props.interaction.read_only;
    let section_label_classes = props.build_section_label_classes();
    let select_classes = props.build_select_classes();
    let preset_classes = shared::build_classes(&[
        "inline-flex min-h-9 items-center justify-center rounded-full border border-border bg-background px-3 text-sm",
        props.preset_class.as_str(),
    ]);
    let part_input_expr = format!(
        "const weeks = Number(${base}_weeks || 0); const days = Number(${base}_days || 0); const hours = Number(${base}_hours || 0); const minutes = Number(${base}_minutes || 0); ${base}_total = weeks * 10080 + days * 1440 + hours * 60 + minutes;"
    );
    html! {
        div id=(maud::display(format_args!("{control_id}-popover"))) role="dialog" aria-label="Duration picker" class=(props.build_popover_classes()) style="display:none" data-attr:style=(maud::display(format_args!("'top:' + ${base}_popover_top + 'px;left:' + ${base}_popover_left + 'px;display:' + (${base}_open ? 'block' : 'none')"))) data-on:keydown=(maud::display(format_args!("if (evt.key === 'Escape') {{ evt.preventDefault(); ${base}_open = false }}"))) {
            div class="flex flex-col gap-4" {
                div class="space-y-2" {
                    div class=(&section_label_classes) { "Duration" }
                    input type="text" id=(maud::display(format_args!("{control_id}-editor"))) name=[optional(&props.text_field_name())] value=[optional(&ctx.initial_display)] class=(display_classes) disabled[locked] data-bind=(maud::display(format_args!("{base}_display"))) data-attr:aria-invalid=(maud::display(format_args!("${base}_error !== '' ? 'true' : null"))) data-on:input=(maud::display(format_args!("const rawInput = String(evt.target.value ?? ''); ${base}_display = rawInput;"))) data-on:blur=(maud::display(format_args!("if (${base}_display === '') {{ ${base}_summary = '' }}")));
                    p class="text-xs text-destructive" role="alert" data-text=(maud::display(format_args!("${base}_error"))) data-class:hidden=(maud::display(format_args!("${base}_error === '' || !${base}_open"))) {}
                }
                div class="flex flex-wrap items-start justify-between gap-3" {
                    div class="space-y-3" {
                        div class="inline-flex items-center rounded-full border border-primary/20 bg-primary/5 px-3 py-1 text-xs font-semibold uppercase tracking-[0.12em] text-primary" { "Stored as minutes" }
                        div class="space-y-2" {
                            div class=(&section_label_classes) { "Summary" }
                            p id=(maud::display(format_args!("{control_id}-summary"))) class="text-lg font-semibold leading-tight text-foreground sm:text-xl" aria-live="polite" data-text=(maud::display(format_args!("${base}_summary === '' ? ${base}_no_duration : ${base}_summary"))) {}
                        }
                    }
                    div class="min-w-[9rem] rounded-xl border border-border/50 bg-card/80 p-3" {
                        div class=(&section_label_classes) { "Total minutes" }
                        p class="mt-1 text-2xl font-semibold leading-none text-foreground" data-text=(maud::display(format_args!("${base}_total"))) {}
                    }
                }
                div class="space-y-3 rounded-2xl border border-border/50 bg-background/70 p-4" {
                    div class=(&section_label_classes) { "Parts" }
                    div class="flex flex-wrap gap-2" {
                        @for (suffix, label) in [("weeks", "weeks"), ("days", "days"), ("hours", "hours"), ("minutes", "minutes")] {
                            div class="inline-flex items-center gap-2 rounded-full border border-border/60 bg-card/70 px-3 py-1.5 text-sm text-foreground" {
                                span class="font-semibold" data-text=(maud::display(format_args!("${base}_{suffix}"))) {}
                                span { (label) }
                            }
                        }
                    }
                    div class="flex flex-wrap items-start justify-between gap-3" {
                        p class="max-w-xl text-xs leading-relaxed text-muted-foreground" { "Edit the individual parts or type a compact duration." }
                        button type="button" class="inline-flex min-h-9 items-center justify-center rounded-md border border-border bg-background px-3 text-xs font-medium text-foreground" disabled[locked] data-on:click=(maud::display(format_args!("${base}_parts_open = !${base}_parts_open"))) data-attr:aria-expanded=(maud::display(format_args!("${base}_parts_open"))) data-text=(maud::display(format_args!("${base}_parts_open ? ${base}_done_editing : ${base}_edit_parts"))) {}
                    }
                    div class="grid grid-cols-2 gap-3 border-t border-border/50 pt-4 xl:grid-cols-4" style="display:none" data-show=(maud::display(format_args!("${base}_parts_open"))) {
                        div class="space-y-1.5" { label for=(maud::display(format_args!("{control_id}-weeks"))) class="text-sm font-medium leading-none text-foreground" { "Weeks" } input type="number" id=(maud::display(format_args!("{control_id}-weeks"))) name=[optional(&props.weeks_field_name())] class=(&select_classes) disabled[locked] data-bind=(maud::display(format_args!("{base}_weeks"))) data-on:input=(&part_input_expr); }
                        div class="space-y-1.5" { label for=(maud::display(format_args!("{control_id}-days"))) class="text-sm font-medium leading-none text-foreground" { "Days" } input type="number" id=(maud::display(format_args!("{control_id}-days"))) name=[optional(&props.days_field_name())] class=(&select_classes) disabled[locked] data-bind=(maud::display(format_args!("{base}_days"))) data-on:input=(&part_input_expr); }
                        div class="space-y-1.5" { label for=(maud::display(format_args!("{control_id}-hours"))) class="text-sm font-medium leading-none text-foreground" { "Hours" } input type="number" id=(maud::display(format_args!("{control_id}-hours"))) name=[optional(&props.hours_field_name())] class=(&select_classes) disabled[locked] data-bind=(maud::display(format_args!("{base}_hours"))) data-on:input=(&part_input_expr); }
                        div class="space-y-1.5" { label for=(maud::display(format_args!("{control_id}-minutes"))) class="text-sm font-medium leading-none text-foreground" { "Minutes" } input type="number" id=(maud::display(format_args!("{control_id}-minutes"))) name=[optional(&props.minutes_field_name())] class=(&select_classes) disabled[locked] data-bind=(maud::display(format_args!("{base}_minutes"))) data-on:input=(&part_input_expr); }
                    }
                }
                div class="border-t border-border/50 pt-4" {
                    div class=(&section_label_classes) { "Presets" }
                    div class="mt-3 flex gap-2 overflow-x-auto pb-1 sm:flex-wrap" {
                        @for &preset in &props.presets {
                            button type="button" class=(&preset_classes) disabled[locked] data-on:click=(maud::display(format_args!("const rawTotal = Number({preset}); ${base}_total = rawTotal; ${base}_display = String(rawTotal);"))) {
                                (maud::display(display_compact_minutes(preset)))
                            }
                        }
                    }
                }
                div class="flex items-center justify-between gap-3 border-t border-border/50 pt-4" {
                    @if !props.interaction.required {
                        button type="button" class=(maud::display(shared::class_list(&["inline-flex min-h-9 items-center rounded-md border border-border px-4 text-sm", props.clear_button_class.as_str()]))) disabled[locked] data-on:click=(maud::display(format_args!("${base}_display = ''; ${base}_summary = ''; ${base}_total = 0"))) { "Clear" }
                    } @else { div {} }
                    button type="button" class="inline-flex min-h-9 items-center justify-center rounded-md bg-primary px-4 text-sm font-medium text-primary-foreground" disabled[locked] data-on:click=(maud::display(format_args!("${base}_open = false; ${base}_parts_open = false"))) { "Apply" }
                }
            }
        }
    }
}

#[must_use]
/// Renders duration picker markup. Initializes the client-side signals used by its bindings. Emits client-side event bindings for its controls.
pub fn DurationPicker(props: &DurationPickerProps) -> Markup {
    let ctx = DurationPickerContext::build(props);
    let control_id = ctx.control_id.as_str();
    let base = ctx.base.as_str();
    let described_by: std::borrow::Cow<'_, str> = if !props.aria_described_by.is_empty() {
        std::borrow::Cow::Borrowed(props.aria_described_by.as_str())
    } else if !props.helper_text.is_empty() {
        std::borrow::Cow::Owned(format!("{control_id}-help"))
    } else if props.feedback.error {
        std::borrow::Cow::Owned(format!("{control_id}-error"))
    } else {
        std::borrow::Cow::Borrowed("")
    };
    let display_classes = props.build_display_classes();
    let signals = build_signals_from_context(props, &ctx);
    let locked = props.interaction.disabled || props.interaction.read_only;
    html! {
        div
            class=(props.build_wrapper_classes())
            data-signals=(signals)
            data-on:click__outside=(maud::display(format_args!("${base}_open = false")))
            data-on:resize__window=(maud::display(format_args!("if (${base}_open) {{ /* reposition */ }}")))
            data-on:scroll__window=(maud::display(format_args!("if (${base}_open) {{ /* reposition */ }}")))
        {
            input type="hidden" id=(maud::display(format_args!("{control_id}-value"))) name=[optional(&props.name)] value=[optional(&ctx.initial_hidden)] disabled[props.interaction.disabled] data-on:change=(maud::display(format_args!("${base}_total = evt.target.value")));
            div class="relative" {
                input
                    type="text"
                    readonly
                    id=(control_id)
                    value=[optional(&ctx.initial_display)]
                    placeholder=[optional(&props.placeholder)]
                    class=(&display_classes)
                    required[props.interaction.required]
                    disabled[locked]
                    aria-label=[optional(&props.aria_label)]
                    aria-describedby=[optional(&described_by)]
                    aria-invalid=[if props.feedback.error || props.aria_invalid { Some("true") } else { None }]
                    data-bind=(maud::display(format_args!("{base}_display")))
                    data-attr:aria-expanded=(maud::display(format_args!("String(${base}_open)")))
                    data-attr:aria-invalid=(maud::display(format_args!("${base}_error !== '' ? 'true' : null")))
                    data-on:focus=(maud::display(format_args!("${base}_open = true")))
                    data-on:click=(maud::display(format_args!("${base}_open = true")))
                    data-on:keydown=(maud::display(format_args!("if (evt.key === 'Enter' || evt.key === ' ' || evt.key === 'ArrowDown') {{ evt.preventDefault(); ${base}_open = true }}")));
                button type="button" class=(maud::display(shared::class_list(&["absolute inset-y-0 right-0 flex items-center pr-3", props.trigger_button_class.as_str()]))) aria-label="Open duration picker" disabled[locked] data-attr:aria-expanded=(maud::display(format_args!("String(${base}_open)"))) data-on:mousedown="evt.preventDefault();" data-on:click=(maud::display(format_args!("evt.preventDefault(); evt.stopPropagation(); ${base}_open = !${base}_open"))) {
                    (DURATION_CLOCK_ICON)
                }
            }
            @if !props.helper_text.is_empty() {
                p id=(maud::display(format_args!("{control_id}-help"))) class="text-xs leading-relaxed text-muted-foreground" { (&props.helper_text) }
            }
            (render_duration_popover(props, &ctx, &display_classes))
            @if props.feedback.error && props.feedback.show_error && !props.error_message.is_empty() {
                p id=(maud::display(format_args!("{control_id}-error"))) class="mt-1.5 text-xs text-destructive" role="alert" data-text=(maud::display(format_args!("${base}_error"))) { (&props.error_message) }
            }
        }
    }
}

#[must_use]
/// Renders duration picker with label markup.
pub fn DurationPickerWithLabel(
    props: &DurationPickerProps,
    label: &str,
    helperText: &str,
) -> Markup {
    html! {
        div class="space-y-1.5" {
            @if !label.is_empty() {
                label for=(props.control_id()) class=(shared::build_classes(&["text-sm font-medium leading-none peer-disabled:cursor-not-allowed peer-disabled:opacity-70", if props.feedback.error { "text-destructive" } else { "" }])) {
                    (label)
                    @if props.interaction.required { span class="ml-1 text-destructive" aria-label="required" { "*" } }
                }
            }
            (DurationPicker(props))
            @if !helperText.is_empty() && !props.feedback.error {
                p class="text-xs text-muted-foreground" { (helperText) }
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies customer duration inputs reject minute overflow.
    fn customer_duration_inputs_reject_minute_overflow() {
        let invalid = ParsedDuration {
            minutes: 0,
            valid: false,
        };
        for input in [
            "2147483647 minutes and 1 minute",
            "35791395h0",
            "P213045W",
            "PT2147483647M1M",
            "999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999999h",
        ] {
            assert_eq!(parseDuration(input), invalid, "{input}");
        }
        assert_eq!(
            parseDuration("2147483647 minutes"),
            ParsedDuration {
                minutes: i32::MAX,
                valid: true
            }
        );
        assert_eq!(
            parseDuration("35791394h7"),
            ParsedDuration {
                minutes: i32::MAX,
                valid: true
            }
        );
    }

    /// Asserts contains in rendered HTML, reporting the output on failure.
    fn assert_contains(html: &str, expected: &str) {
        assert!(html.contains(expected), "missing `{expected}` in `{html}`");
    }

    #[test]
    /// Verifies helpers build duration ids signals and expressions.
    fn helpers_build_duration_ids_signals_and_expressions() {
        let props = DurationPickerProps::default()
            .with_name("event duration")
            .with_value("90");
        assert_eq!(props.control_id(), "event-duration");
        assert_eq!(props.hidden_input_id(), "event-duration-value");
        assert_eq!(props.editor_input_id(), "event-duration-editor");
        assert_eq!(props.text_field_name(), "event duration_text");
        assert_eq!(props.signal_base(), "du_event_duration");
        assert_eq!(props.total_signal(), "du_event_duration_total");
        assert_eq!(initialHiddenValue(&props), "90");
        assert_eq!(initialDisplayValue(&props), "1 hour 30 minutes");
        assert_eq!(
            initialDisplayValue(&props.clone().with_display_value("1h 30m")),
            "1h 30m"
        );
        assert_eq!(sanitizeDOMID(" event duration! "), "event-duration");
        assert_eq!(sanitizeDOMID("!!!"), "durationpicker");
        assert_eq!(sanitizeSignalBase("123.duration"), "du_du_123_duration");
        assert_eq!(parseDuration("").valid, false);
        assert_eq!(
            parseDuration("90"),
            ParsedDuration {
                minutes: 90,
                valid: true
            }
        );
        assert_eq!(
            parseDuration("P1W2DT3H4M"),
            ParsedDuration {
                minutes: 13_144,
                valid: true
            }
        );
        assert_eq!(parseDuration("P").valid, false);
        assert_eq!(parseDuration("PT1T").valid, false);
        assert_eq!(parseDuration("PTM").valid, false);
        assert_eq!(parseDuration("P1H").valid, false);
        assert_eq!(parseDuration("PT1").valid, false);
        assert_eq!(parseDuration("PT0M").valid, false);
        assert_eq!(parseDuration("1:30").minutes, 90);
        assert_eq!(parseDuration(":30").valid, false);
        assert_eq!(parseDuration("1:70").valid, false);
        assert_eq!(parseDuration("1h30").minutes, 90);
        assert_eq!(parseDuration("1h70").valid, false);
        assert_eq!(parseDuration("1.5 hours and 30 minutes").minutes, 120);
        assert_eq!(parseTokenizedDuration("1h nope 2m").valid, false);
        assert_eq!(parseTokenizedDuration("1 mystery").valid, false);
        assert!(validDurationSeparator(" and / + "));
        assert!(!validDurationSeparator(" nope "));
        assert_eq!(durationUnitMinutes("weeks"), Some(10080.0));
        assert_eq!(durationUnitMinutes("días"), Some(1440.0));
        assert_eq!(durationUnitMinutes("hrs"), Some(60.0));
        assert_eq!(durationUnitMinutes("mins"), Some(1.0));
        assert_eq!(durationUnitMinutes("bogus"), None);
        assert_eq!(parseInt(" 42 "), 42);
        assert_eq!(parseInt("bad"), 0);
        assert_eq!(
            breakdownDuration(10_150),
            DurationParts {
                weeks: 1,
                days: 0,
                hours: 1,
                minutes: 10
            }
        );
        assert_eq!(
            breakdownDuration(0),
            DurationParts {
                weeks: 0,
                days: 0,
                hours: 0,
                minutes: 0
            }
        );
        assert_eq!(normalizeMinutes(0, 0), (String::new(), 0, true));
        assert_eq!(normalizeMinutes(90, 120), ("90".to_string(), 90, true));
        assert_eq!(normalizeMinutes(130, 120), (String::new(), 0, false));
        assert_eq!(ParseDurationMinutes("2h"), Some(120));
        assert_eq!(ParseDurationMinutes("bad"), None);
        assert_eq!(NormalizeDurationValue(""), Some(String::new()));
        assert_eq!(NormalizeDurationValue("1h 30m"), Some("90".to_string()));
        assert_eq!(NormalizeDurationValue("bad"), None);
        assert_eq!(
            CanonicalMinutesFromParts("1", "30", 5, 0),
            Some(("90".to_string(), 90))
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "", "", 1, 0),
            Some((String::new(), 0))
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("1", "2", "3", "30", 5, 0),
            Some(("13170".to_string(), 13170))
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("bad", "", "", "", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "bad", "", "", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "bad", "", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "", "bad", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "-1", "", "", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "-1", "", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "", "60", 1, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "", "7", 5, 0),
            None
        );
        assert_eq!(
            CanonicalMinutesFromStructuredParts("", "", "3", "30", 0, 120),
            None
        );
        assert_eq!(defaultIfBlank("", "0"), "0");
        assert_eq!(defaultIfBlank("7", "0"), "7");
        assert_eq!(
            localizedDurationParts(90),
            vec!["1 hour".to_string(), "30 minutes".to_string()]
        );
        assert!(localizedDurationParts(0).is_empty());
        assert_eq!(localizedDurationJoiner(), " ");
        assert_eq!(FormatDuration(""), "");
        assert_eq!(FormatDuration("bad"), "bad");
        assert_eq!(FormatDuration("0"), "");
        assert_eq!(FormatDuration("90"), "1 hour 30 minutes");
        assert_eq!(FormatCompactDuration(""), "");
        assert_eq!(FormatCompactDuration("bad"), "bad");
        assert_eq!(FormatCompactDuration("0"), "");
        assert_eq!(FormatCompactDuration("10080"), "1w");
        assert_eq!(FormatCompactDuration("1440"), "1d");
        assert_eq!(FormatCompactDuration("60"), "1h");
        assert_eq!(FormatCompactDuration("45"), "45m");
        assert_eq!(
            resolvePlaceholder(&DurationPickerProps::default()),
            "Enter duration"
        );
        assert_eq!(
            resolvePlaceholder(&DurationPickerProps {
                placeholder: "How long?".to_string(),
                ..DurationPickerProps::default()
            }),
            "How long?"
        );
        assert_eq!(
            resolveHelperText(&DurationPickerProps::default()),
            "Examples: 90m, 1h 30m, 2 days"
        );
        assert_eq!(
            resolveHelperText(&DurationPickerProps::default().with_helper_text("Help")),
            "Help"
        );
        assert_eq!(resolveInvalidText(), "Enter a valid duration");
        assert_eq!(initialDurationMinutes(&props), 90);
        assert_eq!(
            initialDurationMinutes(
                &DurationPickerProps::default()
                    .with_value("130")
                    .with_max_minutes(120)
            ),
            0
        );
        assert_eq!(
            initialHiddenValue(&DurationPickerProps::default().with_value("bad")),
            "bad"
        );
        assert_eq!(
            initialDisplayValue(&DurationPickerProps::default().with_value("bad")),
            "bad"
        );
        assert_eq!(jsStringLiteral("a'b"), "\"a'b\"");
        assert!(jsDurationParserExpr("rawInput").contains("rawValue"));
        assert!(durationSummaryExpr(&props, "total").contains("du_event_duration_summary"));
        assert_eq!(max(3, 5), 5);
        assert_eq!(max(7, 5), 7);
        assert!(buildSignals(&props).contains("\"du_event_duration_total\":90"));
        assert!(buildSignals(&props).contains("\"du_event_duration_hours\":1"));
        assert!(buildSignals(&props).contains("\"du_event_duration_minutes\":30"));
        assert!(popoverStyleExpr(&props).contains("$du_event_duration_popover_top"));
        assert!(props.part_input_expr().contains("weeks * 10080"));
        assert!(
            props
                .set_total_expr(15)
                .contains("const rawTotal = Number(15);")
        );
        assert!(
            props
                .clear_expr()
                .contains("$du_event_duration_display = ''")
        );

        let attr_id = DurationPickerProps::default().with_attribute("id", "from-attrs");
        assert_eq!(attr_id.control_id(), "from-attrs");
        assert_eq!(
            DurationPickerProps::default().control_id(),
            "durationpicker"
        );

        let mut success = DurationPickerProps::default()
            .with_name("success duration")
            .with_max_minutes(120)
            .with_presets(vec![5, 10])
            .with_class("wrapper-extra")
            .with_attribute("data-testid", "duration");
        success.feedback.success = true;
        assert_eq!(success.max_minutes, 120);
        assert_eq!(success.presets, vec![5, 10]);
        assert!(success.build_wrapper_classes().contains("wrapper-extra"));
        assert!(success.build_display_classes().contains("border-success"));
        assert_eq!(
            success.attributes.get("data-testid").map(String::as_str),
            Some("duration")
        );
    }

    #[test]
    /// Verifies durationpicker renders datastar bindings parts and presets.
    fn durationpicker_renders_datastar_bindings_parts_and_presets() {
        let props = DurationPickerProps::default()
            .with_name("duration")
            .with_value("60")
            .with_helper_text("Stored as minutes")
            .with_presets(vec![15, 60]);
        let output = DurationPicker(&props).into_string();
        assert_contains(&output, r#"&quot;du_duration_open&quot;:false"#);
        assert_contains(&output, r#"&quot;du_duration_total&quot;:60"#);
        assert_contains(
            &output,
            r#"&quot;du_duration_summary&quot;:&quot;1 hour&quot;"#,
        );
        assert_contains(
            &output,
            r#"data-on:click__outside="$du_duration_open = false""#,
        );
        assert_contains(&output, r#"data-bind="du_duration_display""#);
        assert_contains(
            &output,
            r#"data-attr:aria-invalid="$du_duration_error !== '' ? 'true' : null""#,
        );
        assert_contains(&output, r#"data-text="$du_duration_error""#);
        assert_contains(&output, r#"data-text="$du_duration_total""#);
        assert_contains(&output, r#"data-bind="du_duration_weeks""#);
        assert_contains(&output, r#"data-bind="du_duration_days""#);
        assert_contains(&output, r#"data-bind="du_duration_hours""#);
        assert_contains(&output, r#"data-bind="du_duration_minutes""#);
        assert_contains(&output, r#"data-show="$du_duration_parts_open""#);
        assert_contains(&output, r#"data-on:click="const rawTotal = Number(15);"#);
        assert_contains(&output, "Stored as minutes");
    }

    #[test]
    /// Verifies durationpicker with label required and error states render.
    fn durationpicker_with_label_required_and_error_states_render() {
        let props = DurationPickerProps::default()
            .with_id("length")
            .with_required(true);
        let output = DurationPickerWithLabel(&props, "Length", "Use minutes").into_string();
        assert_contains(&output, r#"<label for="length""#);
        assert_contains(&output, r#"aria-label="required""#);
        assert_contains(&output, "Use minutes");
        assert!(!output.contains(">Clear</button>"));

        let error = DurationPickerWithLabel(&props.with_error("Too long"), "Length", "Use minutes")
            .into_string();
        assert_contains(&error, "text-destructive");
        assert_contains(&error, "Too long");
        assert!(!error.contains("Use minutes"));

        let error_only =
            DurationPicker(&DurationPickerProps::default().with_error("Bad")).into_string();
        assert_contains(&error_only, r#"aria-describedby="durationpicker-error""#);
        let mut described = DurationPickerProps::default();
        described.aria_described_by = "external-help".to_string();
        let described_html = DurationPicker(&described).into_string();
        assert_contains(&described_html, r#"aria-describedby="external-help""#);
    }
}
