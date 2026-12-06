//! Mod markup, configuration, and rendering helpers.

/// Accordion renderers and configuration.
pub mod accordion;
/// Accountmenu renderers and configuration.
pub mod accountmenu;
/// Activityfeed renderers and configuration.
pub mod activityfeed;
/// Aiicon renderers and configuration.
pub mod aiicon;
/// Alert renderers and configuration.
pub mod alert;
/// Analytics renderers and configuration.
pub mod analytics;
/// Aspectratio renderers and configuration.
pub mod aspectratio;
/// Autocomplete renderers and configuration.
pub mod autocomplete;
/// Avatar renderers and configuration.
pub mod avatar;
/// Backlink renderers and configuration.
pub mod backlink;
/// Badge renderers and configuration.
pub mod badge;
/// Blockquote renderers and configuration.
pub mod blockquote;
/// Bottomnav renderers and configuration.
pub mod bottomnav;
/// Breadcrumb renderers and configuration.
pub mod breadcrumb;
/// Button renderers and configuration.
pub mod button;
/// Card renderers and configuration.
pub mod card;
/// Carousel renderers and configuration.
pub mod carousel;
/// Chatinput renderers and configuration.
pub mod chatinput;
/// Chatmessage renderers and configuration.
pub mod chatmessage;
/// Checkbox renderers and configuration.
pub mod checkbox;
/// Checkmarkitem renderers and configuration.
pub mod checkmarkitem;
/// Checkmarklist renderers and configuration.
pub mod checkmarklist;
/// Circularprogress renderers and configuration.
pub mod circularprogress;
/// Code renderers and configuration.
pub mod code;
/// Collapsible renderers and configuration.
pub mod collapsible;
/// Command renderers and configuration.
pub mod command;
/// Companylogo renderers and configuration.
pub mod companylogo;
/// Companylogosgrid renderers and configuration.
pub mod companylogosgrid;
/// Confirmdialog renderers and configuration.
pub mod confirmdialog;
/// Container renderers and configuration.
pub mod container;
/// Copybutton renderers and configuration.
pub mod copybutton;
/// Dashboard renderers and configuration.
pub mod dashboard;
/// Datepicker renderers and configuration.
pub mod datepicker;
/// Datetimepicker renderers and configuration.
pub mod datetimepicker;
/// Democard renderers and configuration.
pub mod democard;
/// Dialog renderers and configuration.
pub mod dialog;
/// Divider renderers and configuration.
pub mod divider;
/// Document renderers and configuration.
pub mod document;
/// Drawer renderers and configuration.
pub mod drawer;
/// Durationbadge renderers and configuration.
pub mod durationbadge;
/// Durationpicker renderers and configuration.
pub mod durationpicker;
/// Emptystate renderers and configuration.
pub mod emptystate;
/// Featuregrid renderers and configuration.
pub mod featuregrid;
/// Field renderers and configuration.
pub mod field;
/// Form renderers and configuration.
pub mod form;
/// Formerror renderers and configuration.
pub mod formerror;
/// Formfield renderers and configuration.
pub mod formfield;
/// Gamification renderers and configuration.
pub mod gamification;
/// Gradienttext renderers and configuration.
pub mod gradienttext;
/// Grid renderers and configuration.
pub mod grid;
/// Heading renderers and configuration.
pub mod heading;
/// Iconbox renderers and configuration.
pub mod iconbox;
/// Icons renderers and configuration.
pub mod icons;
/// Image renderers and configuration.
pub mod image;
/// Indicators renderers and configuration.
pub mod indicators;
/// Input renderers and configuration.
pub mod input;
/// Label renderers and configuration.
pub mod label;
/// Languageselector renderers and configuration.
pub mod languageselector;
/// Learning renderers and configuration.
pub mod learning;
/// List renderers and configuration.
pub mod list;
/// Megadropdown renderers and configuration.
pub mod megadropdown;
/// Megamenufooter renderers and configuration.
pub mod megamenufooter;
/// Menu renderers and configuration.
pub mod menu;
/// Mermaid renderers and configuration.
pub mod mermaid;
/// Minimalfeaturelink renderers and configuration.
pub mod minimalfeaturelink;
/// Nav renderers and configuration.
pub mod nav;
/// Navigationarrow renderers and configuration.
pub mod navigationarrow;
/// Pagination renderers and configuration.
pub mod pagination;
/// Paginationdots renderers and configuration.
pub mod paginationdots;
/// Playbutton renderers and configuration.
pub mod playbutton;
/// Popover renderers and configuration.
pub mod popover;
/// Producticoncard renderers and configuration.
pub mod producticoncard;
/// Producticongrid renderers and configuration.
pub mod producticongrid;
/// Productlink renderers and configuration.
pub mod productlink;
/// Progress renderers and configuration.
pub mod progress;
/// Radio renderers and configuration.
pub mod radio;
/// Resourceui renderers and configuration.
pub mod resourceui;
/// Scrollarea renderers and configuration.
pub mod scrollarea;
/// Select renderers and configuration.
pub mod select;
/// Selectfield renderers and configuration.
pub mod selectfield;
/// Separator renderers and configuration.
pub mod separator;
/// Sidebar renderers and configuration.
pub mod sidebar;
/// Skeleton renderers and configuration.
pub mod skeleton;
/// Slidepager renderers and configuration.
pub mod slidepager;
/// Slider renderers and configuration.
pub mod slider;
/// Stack renderers and configuration.
pub mod stack;
/// Starrating renderers and configuration.
pub mod starrating;
/// Statcard renderers and configuration.
pub mod statcard;
/// Statsbar renderers and configuration.
pub mod statsbar;
/// Stepper renderers and configuration.
pub mod stepper;
/// Svg renderers and configuration.
pub mod svg;
/// Switch renderers and configuration.
pub mod switch;
/// Switchfield renderers and configuration.
pub mod switchfield;
/// Table renderers and configuration.
pub mod table;
/// Tabs renderers and configuration.
pub mod tabs;
/// Testimonialcard renderers and configuration.
pub mod testimonialcard;
/// Testimonialcarousel renderers and configuration.
pub mod testimonialcarousel;
/// Text renderers and configuration.
pub mod text;
/// Textarea renderers and configuration.
pub mod textarea;
/// Themetoggle renderers and configuration.
pub mod themetoggle;
/// Timeago renderers and configuration.
pub mod timeago;
/// Toast renderers and configuration.
pub mod toast;
/// Tooltip renderers and configuration.
pub mod tooltip;
/// Topnav renderers and configuration.
pub mod topnav;
/// Uploadarea renderers and configuration.
pub mod uploadarea;
/// Videocontainer renderers and configuration.
pub mod videocontainer;
/// Videoplayer renderers and configuration.
pub mod videoplayer;

use crate::components::ComponentInfo;

/// Module registries combined to enumerate every renderer in this component family.
const COMPONENT_GROUPS: &[&[ComponentInfo]] = &[
    accordion::COMPONENTS,
    accountmenu::COMPONENTS,
    activityfeed::COMPONENTS,
    aiicon::COMPONENTS,
    alert::COMPONENTS,
    analytics::COMPONENTS,
    aspectratio::COMPONENTS,
    autocomplete::COMPONENTS,
    avatar::COMPONENTS,
    backlink::COMPONENTS,
    badge::COMPONENTS,
    blockquote::COMPONENTS,
    bottomnav::COMPONENTS,
    breadcrumb::COMPONENTS,
    button::COMPONENTS,
    card::COMPONENTS,
    carousel::COMPONENTS,
    chatinput::COMPONENTS,
    chatmessage::COMPONENTS,
    checkbox::COMPONENTS,
    checkmarkitem::COMPONENTS,
    checkmarklist::COMPONENTS,
    circularprogress::COMPONENTS,
    code::COMPONENTS,
    collapsible::COMPONENTS,
    command::COMPONENTS,
    companylogo::COMPONENTS,
    companylogosgrid::COMPONENTS,
    confirmdialog::COMPONENTS,
    container::COMPONENTS,
    copybutton::COMPONENTS,
    dashboard::COMPONENTS,
    datepicker::COMPONENTS,
    datetimepicker::COMPONENTS,
    democard::COMPONENTS,
    dialog::COMPONENTS,
    divider::COMPONENTS,
    document::COMPONENTS,
    drawer::COMPONENTS,
    durationbadge::COMPONENTS,
    durationpicker::COMPONENTS,
    emptystate::COMPONENTS,
    featuregrid::COMPONENTS,
    field::COMPONENTS,
    form::COMPONENTS,
    formerror::COMPONENTS,
    formfield::COMPONENTS,
    gamification::COMPONENTS,
    gradienttext::COMPONENTS,
    grid::COMPONENTS,
    heading::COMPONENTS,
    iconbox::COMPONENTS,
    icons::COMPONENTS,
    image::COMPONENTS,
    indicators::COMPONENTS,
    input::COMPONENTS,
    label::COMPONENTS,
    languageselector::COMPONENTS,
    learning::COMPONENTS,
    list::COMPONENTS,
    megadropdown::COMPONENTS,
    megamenufooter::COMPONENTS,
    menu::COMPONENTS,
    mermaid::COMPONENTS,
    minimalfeaturelink::COMPONENTS,
    nav::COMPONENTS,
    navigationarrow::COMPONENTS,
    pagination::COMPONENTS,
    paginationdots::COMPONENTS,
    playbutton::COMPONENTS,
    popover::COMPONENTS,
    producticoncard::COMPONENTS,
    producticongrid::COMPONENTS,
    productlink::COMPONENTS,
    progress::COMPONENTS,
    radio::COMPONENTS,
    resourceui::COMPONENTS,
    scrollarea::COMPONENTS,
    select::COMPONENTS,
    selectfield::COMPONENTS,
    separator::COMPONENTS,
    sidebar::COMPONENTS,
    skeleton::COMPONENTS,
    slidepager::COMPONENTS,
    slider::COMPONENTS,
    stack::COMPONENTS,
    starrating::COMPONENTS,
    statcard::COMPONENTS,
    statsbar::COMPONENTS,
    stepper::COMPONENTS,
    switch::COMPONENTS,
    switchfield::COMPONENTS,
    svg::COMPONENTS,
    table::COMPONENTS,
    tabs::COMPONENTS,
    testimonialcard::COMPONENTS,
    testimonialcarousel::COMPONENTS,
    text::COMPONENTS,
    textarea::COMPONENTS,
    themetoggle::COMPONENTS,
    timeago::COMPONENTS,
    toast::COMPONENTS,
    tooltip::COMPONENTS,
    topnav::COMPONENTS,
    uploadarea::COMPONENTS,
    videocontainer::COMPONENTS,
    videoplayer::COMPONENTS,
];

#[must_use]
/// Collects the named renderers from this family's module registries in declaration order.
pub fn all_components() -> Vec<ComponentInfo> {
    let total = COMPONENT_GROUPS.iter().map(|group| group.len()).sum();
    let mut components = Vec::with_capacity(total);
    for group in COMPONENT_GROUPS {
        components.extend_from_slice(group);
    }
    components
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;
    use crate::components::shared;
    use maud::html;

    #[test]
    /// Verifies all components includes every unstyled module registry.
    fn all_components_includes_every_unstyled_module_registry() {
        let components = all_components();
        let expected_len = accordion::COMPONENTS.len()
            + accountmenu::COMPONENTS.len()
            + activityfeed::COMPONENTS.len()
            + aiicon::COMPONENTS.len()
            + alert::COMPONENTS.len()
            + analytics::COMPONENTS.len()
            + aspectratio::COMPONENTS.len()
            + autocomplete::COMPONENTS.len()
            + avatar::COMPONENTS.len()
            + backlink::COMPONENTS.len()
            + badge::COMPONENTS.len()
            + blockquote::COMPONENTS.len()
            + bottomnav::COMPONENTS.len()
            + breadcrumb::COMPONENTS.len()
            + button::COMPONENTS.len()
            + card::COMPONENTS.len()
            + carousel::COMPONENTS.len()
            + chatinput::COMPONENTS.len()
            + chatmessage::COMPONENTS.len()
            + checkbox::COMPONENTS.len()
            + checkmarkitem::COMPONENTS.len()
            + checkmarklist::COMPONENTS.len()
            + circularprogress::COMPONENTS.len()
            + code::COMPONENTS.len()
            + collapsible::COMPONENTS.len()
            + command::COMPONENTS.len()
            + companylogo::COMPONENTS.len()
            + companylogosgrid::COMPONENTS.len()
            + confirmdialog::COMPONENTS.len()
            + container::COMPONENTS.len()
            + copybutton::COMPONENTS.len()
            + dashboard::COMPONENTS.len()
            + datepicker::COMPONENTS.len()
            + datetimepicker::COMPONENTS.len()
            + democard::COMPONENTS.len()
            + dialog::COMPONENTS.len()
            + divider::COMPONENTS.len()
            + document::COMPONENTS.len()
            + drawer::COMPONENTS.len()
            + durationbadge::COMPONENTS.len()
            + durationpicker::COMPONENTS.len()
            + emptystate::COMPONENTS.len()
            + featuregrid::COMPONENTS.len()
            + field::COMPONENTS.len()
            + form::COMPONENTS.len()
            + formerror::COMPONENTS.len()
            + formfield::COMPONENTS.len()
            + gamification::COMPONENTS.len()
            + gradienttext::COMPONENTS.len()
            + grid::COMPONENTS.len()
            + heading::COMPONENTS.len()
            + iconbox::COMPONENTS.len()
            + icons::COMPONENTS.len()
            + image::COMPONENTS.len()
            + indicators::COMPONENTS.len()
            + input::COMPONENTS.len()
            + label::COMPONENTS.len()
            + languageselector::COMPONENTS.len()
            + learning::COMPONENTS.len()
            + list::COMPONENTS.len()
            + megadropdown::COMPONENTS.len()
            + megamenufooter::COMPONENTS.len()
            + menu::COMPONENTS.len()
            + mermaid::COMPONENTS.len()
            + minimalfeaturelink::COMPONENTS.len()
            + nav::COMPONENTS.len()
            + navigationarrow::COMPONENTS.len()
            + pagination::COMPONENTS.len()
            + paginationdots::COMPONENTS.len()
            + playbutton::COMPONENTS.len()
            + popover::COMPONENTS.len()
            + producticoncard::COMPONENTS.len()
            + producticongrid::COMPONENTS.len()
            + productlink::COMPONENTS.len()
            + progress::COMPONENTS.len()
            + radio::COMPONENTS.len()
            + scrollarea::COMPONENTS.len()
            + select::COMPONENTS.len()
            + selectfield::COMPONENTS.len()
            + separator::COMPONENTS.len()
            + sidebar::COMPONENTS.len()
            + skeleton::COMPONENTS.len()
            + slidepager::COMPONENTS.len()
            + slider::COMPONENTS.len()
            + stack::COMPONENTS.len()
            + starrating::COMPONENTS.len()
            + statcard::COMPONENTS.len()
            + statsbar::COMPONENTS.len()
            + stepper::COMPONENTS.len()
            + switch::COMPONENTS.len()
            + switchfield::COMPONENTS.len()
            + svg::COMPONENTS.len()
            + table::COMPONENTS.len()
            + tabs::COMPONENTS.len()
            + testimonialcard::COMPONENTS.len()
            + testimonialcarousel::COMPONENTS.len()
            + text::COMPONENTS.len()
            + textarea::COMPONENTS.len()
            + themetoggle::COMPONENTS.len()
            + timeago::COMPONENTS.len()
            + toast::COMPONENTS.len()
            + tooltip::COMPONENTS.len()
            + topnav::COMPONENTS.len()
            + uploadarea::COMPONENTS.len()
            + videocontainer::COMPONENTS.len()
            + resourceui::COMPONENTS.len()
            + videoplayer::COMPONENTS.len();

        assert_eq!(components.len(), expected_len);
        assert!(
            components
                .iter()
                .all(|component| component.family == "unstyled")
        );
        assert!(
            components
                .iter()
                .any(|component| component.module == "icons")
        );
        assert!(
            components
                .iter()
                .any(|component| component.name == "DatePicker")
        );
        assert!(
            components
                .iter()
                .any(|component| component.name == "DurationPicker")
        );
    }

    #[test]
    /// Verifies public branch variations render real html and helper outputs.
    fn public_branch_variations_render_real_html_and_helper_outputs() {
        let alert_html = alert::Alert(
            &alert::AlertProps {
                aria_live: "",
                role: "",
                ..alert::AlertProps::default()
            },
            html! { "Body" },
        )
        .into_string();
        assert!(alert_html.contains(">Body</div>"));
        assert!(!alert_html.contains("aria-live"));
        assert!(!alert_html.contains("role=\"alert\""));

        let chat_input_html =
            chatinput::ChatInput(&chatinput::ChatInputProps::default()).into_string();
        assert!(chat_input_html.contains("<textarea"));
        assert!(!chat_input_html.contains("text-[11px] text-muted-foreground"));

        let mermaid = "<pre><code class=\"language-mermaid\">graph TD</code></pre>";
        assert!(!chatmessage::getRichContentClasses(true, mermaid).contains("w-full max-w-none"));

        let code_html = code::Code(
            &code::CodeProps::default().with_inline(false),
            html! { "let x = 1;" },
        )
        .into_string();
        assert!(code_html.contains("<code"));
        assert!(!code_html.contains("language-"));

        let date_html = datepicker::DatePicker(&datepicker::DatePickerProps {
            full_width: true,
            hide_today: true,
            hide_clear: true,
            ..datepicker::DatePickerProps::default()
        })
        .into_string();
        assert!(date_html.contains("w-full"));
        assert!(!date_html.contains(">Today<"));
        assert!(!date_html.contains(">Clear<"));

        let datetime_html = datetimepicker::DateTimePicker(&datetimepicker::DateTimePickerProps {
            full_width: true,
            hide_today: true,
            hide_clear: true,
            ..datetimepicker::DateTimePickerProps::default()
        })
        .into_string();
        assert!(datetime_html.contains("w-full"));
        assert!(!datetime_html.contains(">Today<"));
        assert!(!datetime_html.contains(">Clear<"));

        let dialog_attrs = dialog::DialogProps {
            role: String::new(),
            ..dialog::DialogProps::default()
        }
        .build_attributes();
        assert!(!dialog_attrs.contains_key("role"));
        let trigger_attrs = dialog::DialogTriggerProps {
            type_attr: String::new(),
            ..dialog::DialogTriggerProps::default()
        }
        .build_trigger_attributes();
        assert!(!trigger_attrs.contains_key("type"));
        let content_attrs = dialog::DialogContentProps {
            role: String::new(),
            ..dialog::DialogContentProps::default()
        }
        .build_content_attributes();
        assert!(!content_attrs.contains_key("role"));

        let drawer_trigger_attrs = drawer::triggerButtonAttributes("Toggle drawer", "");
        assert_eq!(
            drawer_trigger_attrs.get("aria-label").map(String::as_str),
            Some("Toggle drawer")
        );
        assert!(!drawer_trigger_attrs.contains_key("data-on:click"));

        assert!(
            durationpicker::DurationPickerProps {
                full_width: true,
                ..durationpicker::DurationPickerProps::default()
            }
            .build_wrapper_classes()
            .contains("w-full")
        );

        let empty_button_html = emptystate::EmptyState(
            &emptystate::EmptyStateProps::default()
                .with_title("Nothing")
                .with_action_on_click("Retry", ""),
            html! {},
        )
        .into_string();
        assert!(empty_button_html.contains("<button"));
        assert!(!empty_button_html.contains("onclick="));

        let field_html = field::Field(
            &field::FieldProps::default()
                .with_helper_text("Help")
                .with_error(true, "Bad"),
            html! { input; },
        )
        .into_string();
        assert!(field_html.contains(">Bad</p>"));
        assert!(!field_html.contains("-helper"));
        assert!(!field_html.contains("-error"));

        let form_error_attrs = formerror::FormErrorProps {
            aria_live: "",
            ..formerror::FormErrorProps::default()
        }
        .build_attributes();
        assert_eq!(
            form_error_attrs.get("role").map(String::as_str),
            Some("alert")
        );
        assert!(!form_error_attrs.contains_key("aria-live"));

        let form_field_html = formfield::FormField(
            &formfield::FormFieldProps::default()
                .with_helper_text("Help")
                .with_error("Bad"),
            html! { input; },
        )
        .into_string();
        assert!(form_field_html.contains("error-slide"));
        assert!(!form_field_html.contains("-helper"));
        assert!(!form_field_html.contains(r#"id="-error""#));
        assert_eq!(
            formfield::FormFieldProps::default()
                .with_aria_described_by("external-help")
                .generate_described_by(),
            "external-help"
        );

        assert!(
            gamification::DifficultyBadgeProps::default()
                .with_level("easy")
                .build_classes()
                .contains("bg-success/10")
        );

        let image_html = image::Image(&image::ImageProps::default().with_loading("")).into_string();
        assert!(image_html.contains("<img"));
        assert!(!image_html.contains("loading="));

        assert!(
            indicators::TimerProps {
                size: shared::SIZE_XL,
                ..indicators::TimerProps::default()
            }
            .build_classes()
            .contains("text-2xl")
        );
        assert_eq!(
            indicators::PaginationProps {
                current_page: 5,
                total_pages: 10,
                max_visible: 5,
                ..indicators::PaginationProps::default()
            }
            .visible_pages(),
            vec![3, 4, 5, 6, 7]
        );
        assert!(
            indicators::SimpleSVGSpinner(shared::SIZE_XL, "spin")
                .into_string()
                .contains("w-10 h-10")
        );
        assert!(
            indicators::QuizResultFragment(1, 3, false)
                .into_string()
                .contains("Quiz failed")
        );

        assert!(
            input::floatingGroupClasses(&input::InputProps::default().with_error(true, "Bad"))
                .contains("is-invalid")
        );
        let floating_error_html = input::FloatingInput(
            &input::InputProps::default().with_error(true, "Bad"),
            "Label",
            "Help",
        )
        .into_string();
        assert!(floating_error_html.contains(">Bad</p>"));
        assert!(!floating_error_html.contains(">Help</p>"));
        assert!(
            input::CommaSeparatedEntryClasses(&input::InputProps {
                size: shared::SIZE_LG,
                ..input::InputProps::default()
            })
            .contains("text-base")
        );

        let label_props = label::LabelProps::default()
            .with_required(false)
            .with_optional(false);
        assert!(!label_props.required);
        assert!(!label_props.optional);

        assert!(
            megadropdown::MegaDropdownTwoColumn("left-col", "right-col",)
                .into_string()
                .contains("left-col")
        );

        let menu_summary_attrs = menu::MenuSummaryProps::default()
            .with_aria_label("Open menu")
            .build_attributes();
        assert_eq!(
            menu_summary_attrs.get("aria-label").map(String::as_str),
            Some("Open menu")
        );

        let nav_attrs = nav::NavProps::default()
            .with_aria_label("Primary")
            .with_aria_described_by("nav-help")
            .build_attributes();
        assert_eq!(
            nav_attrs.get("aria-label").map(String::as_str),
            Some("Primary")
        );
        assert_eq!(
            nav_attrs.get("aria-describedby").map(String::as_str),
            Some("nav-help")
        );
        assert!(
            !navigationarrow::NavigationArrowProps::default()
                .build_attributes()
                .contains_key("data-on:click")
        );
        assert!(
            !playbutton::PlayButtonProps::default()
                .build_attributes()
                .contains_key("data-on:click")
        );

        assert!(
            popover::PopoverProps::default()
                .with_id("pop")
                .build_attributes()
                .contains_key("id")
        );
        let popover_trigger_attrs = popover::PopoverTriggerProps {
            type_attr: String::new(),
            popover_id: "pop".to_string(),
            aria_label: "Open".to_string(),
            ..popover::PopoverTriggerProps::default()
        }
        .build_trigger_attributes();
        assert!(!popover_trigger_attrs.contains_key("type"));
        assert_eq!(
            popover_trigger_attrs
                .get("data-popover-trigger")
                .map(String::as_str),
            Some("pop")
        );
        let popover_content_attrs = popover::PopoverContentProps {
            role: String::new(),
            position: "",
            ..popover::PopoverContentProps::default()
        }
        .build_content_attributes();
        assert!(!popover_content_attrs.contains_key("role"));
        assert!(!popover_content_attrs.contains_key("data-popover-position"));
        assert!(
            popover::PopoverTitleProps::default()
                .with_id("title")
                .build_attributes()
                .contains_key("id")
        );

        let select_attr_html = selectfield::Select(
            &selectfield::SelectProps::default()
                .with_attribute("aria-describedby", "external-help"),
            &[selectfield::SelectOption::new("a", "A")],
        )
        .into_string();
        assert!(select_attr_html.contains(r#"aria-describedby="external-help""#));
        let select_error_html = selectfield::SelectWithGroups(
            &selectfield::SelectProps::default().with_error(true, "Bad"),
            &[selectfield::SelectOptionGroup::new(
                "Group",
                vec![selectfield::SelectOption::new("a", "A")],
            )],
        )
        .into_string();
        assert!(select_error_html.contains(r#"aria-invalid="true""#));
        assert!(!select_error_html.contains(r#"aria-describedby=""#));

        assert_eq!(
            skeleton::SkeletonProps {
                variant: "circle",
                width: String::new(),
                height: "2rem".to_string(),
                ..skeleton::SkeletonProps::default()
            }
            .get_style(),
            "width: 2rem; height: 2rem;"
        );
        assert!(
            skeleton::SkeletonProps {
                width: "10rem".to_string(),
                height: "4rem".to_string(),
                ..skeleton::SkeletonProps::default()
            }
            .get_style()
            .contains("height: 4rem;")
        );

        let switch_attrs = switch::SwitchProps {
            id: "toggle".to_string(),
            checked: true,
            disabled: true,
            ..switch::SwitchProps::default()
        }
        .build_attributes();
        assert_eq!(switch_attrs.get("id").map(String::as_str), Some("toggle"));
        assert_eq!(
            switch_attrs.get("aria-checked").map(String::as_str),
            Some("true")
        );
        assert_eq!(
            switch_attrs.get("disabled").map(String::as_str),
            Some("disabled")
        );
        let switch_html = switch::Switch(&switch::SwitchProps::default()).into_string();
        assert!(!switch_html.contains("value="));

        assert_eq!(switchfield::camel_to_kebab("URLValue"), "u-r-l-value");

        let tabs_attrs = tabs::TabsProps {
            orientation: String::new(),
            ..tabs::TabsProps::default()
        }
        .build_attributes();
        assert!(!tabs_attrs.contains_key("data-orientation"));
        let tab_content_attrs = tabs::TabContentProps::default().build_attributes();
        assert!(!tab_content_attrs.contains_key("data-value"));

        let textarea_html = textarea::Textarea(&textarea::TextareaProps {
            rows: 0,
            ..textarea::TextareaProps::default()
        })
        .into_string();
        assert!(!textarea_html.contains("rows="));
        assert!(
            textarea::TextareaWithCharCount(
                &textarea::TextareaProps {
                    value: "abcd".to_string(),
                    max_length: 4,
                    show_char_count: true,
                    ..textarea::TextareaProps::default()
                },
                "Message"
            )
            .into_string()
            .contains("text-destructive")
        );

        let toast_attrs = toast::ToastProps {
            id: "toast-1".to_string(),
            aria_label: "Saved".to_string(),
            aria_described_by: "toast-desc".to_string(),
            role: String::new(),
            ..toast::ToastProps::default()
        }
        .build_attributes();
        assert_eq!(
            toast_attrs.get("data-toast-id").map(String::as_str),
            Some("toast-1")
        );
        assert_eq!(
            toast_attrs.get("aria-label").map(String::as_str),
            Some("Saved")
        );
        assert!(!toast_attrs.contains_key("role"));
        let toast_container_attrs = toast::ToastContainerProps {
            aria_live: String::new(),
            role: String::new(),
            ..toast::ToastContainerProps::default()
        }
        .build_container_attributes();
        assert_eq!(
            toast_container_attrs.get("aria-label").map(String::as_str),
            Some("Notifications")
        );
        assert!(!toast_container_attrs.contains_key("aria-live"));
        assert!(!toast_container_attrs.contains_key("role"));

        assert!(
            tooltip::TooltipProps::default()
                .with_id("tip")
                .build_attributes()
                .contains_key("id")
        );
        let tooltip_trigger_attrs = tooltip::TooltipTriggerProps::default()
            .with_tooltip_id("tip")
            .build_trigger_attributes();
        assert_eq!(
            tooltip_trigger_attrs
                .get("data-tooltip-trigger")
                .map(String::as_str),
            Some("tip")
        );
        let tooltip_content_attrs = tooltip::TooltipContentProps::default()
            .with_delay(100)
            .build_content_attributes();
        assert_eq!(
            tooltip_content_attrs
                .get("data-tooltip-delay")
                .map(String::as_str),
            Some("100")
        );

        let chat_input_count_html = chatinput::ChatInput(&chatinput::ChatInputProps {
            show_char_count: true,
            max_length: 25,
            ..chatinput::ChatInputProps::default()
        })
        .into_string();
        assert!(chat_input_count_html.contains("0 / 25"));

        let field_helper_html = field::Field(
            &field::FieldProps::default()
                .with_id("email")
                .with_helper_text("Help"),
            html! { input; },
        )
        .into_string();
        assert!(field_helper_html.contains(r#"id="email-helper""#));

        assert_eq!(
            formfield::FormFieldProps::default().generate_described_by(),
            ""
        );
        let form_field_helper_html = formfield::FormField(
            &formfield::FormFieldProps::default()
                .with_for("email")
                .with_helper_text("Help"),
            html! { input; },
        )
        .into_string();
        assert!(form_field_helper_html.contains(r#"id="email-helper""#));

        assert!(
            indicators::TimerProps {
                size: shared::SIZE_SM,
                ..indicators::TimerProps::default()
            }
            .build_classes()
            .contains("text-sm")
        );
        assert!(
            indicators::TimerProps {
                size: shared::SIZE_LG,
                ..indicators::TimerProps::default()
            }
            .build_classes()
            .contains("text-lg")
        );

        assert!(!input::floatingGroupClasses(&input::InputProps::default()).contains("is-invalid"));

        let empty_columns_html = megadropdown::MegaDropdownTwoColumn("", "").into_string();
        assert!(empty_columns_html.contains("<div></div><div></div>"));

        let menu_default_attrs = menu::MenuSummaryProps::default().build_attributes();
        assert!(!menu_default_attrs.contains_key("aria-label"));
        let nav_default_attrs = nav::NavProps::default().build_attributes();
        assert!(!nav_default_attrs.contains_key("aria-label"));

        let popover_default_attrs = popover::PopoverProps::default().build_attributes();
        assert!(!popover_default_attrs.contains_key("id"));
        let popover_default_trigger_attrs =
            popover::PopoverTriggerProps::default().build_trigger_attributes();
        assert!(!popover_default_trigger_attrs.contains_key("data-popover-trigger"));
        let popover_default_title_attrs = popover::PopoverTitleProps::default().build_attributes();
        assert!(!popover_default_title_attrs.contains_key("id"));

        let select_group_attr_html = selectfield::SelectWithGroups(
            &selectfield::SelectProps::default().with_attribute("aria-describedby", "group-help"),
            &[selectfield::SelectOptionGroup::new(
                "Group",
                vec![selectfield::SelectOption::new("a", "A")],
            )],
        )
        .into_string();
        assert!(select_group_attr_html.contains(r#"aria-describedby="group-help""#));

        assert_eq!(
            skeleton::SkeletonProps {
                variant: "circle",
                width: "3rem".to_string(),
                ..skeleton::SkeletonProps::default()
            }
            .get_style(),
            "width: 3rem; height: 3rem;"
        );
        assert_eq!(
            skeleton::SkeletonProps {
                variant: "circle",
                width: String::new(),
                height: String::new(),
                ..skeleton::SkeletonProps::default()
            }
            .get_style(),
            ""
        );
        assert_eq!(
            skeleton::SkeletonProps {
                width: String::new(),
                height: String::new(),
                ..skeleton::SkeletonProps::default()
            }
            .get_style(),
            ""
        );

        let toast_empty_attrs = toast::ToastProps {
            aria_live: String::new(),
            ..toast::ToastProps::default()
        }
        .build_attributes();
        assert!(!toast_empty_attrs.contains_key("aria-live"));
        assert!(!toast_empty_attrs.contains_key("data-toast-id"));

        let tooltip_default_attrs = tooltip::TooltipProps::default().build_attributes();
        assert!(!tooltip_default_attrs.contains_key("id"));
        let tooltip_default_trigger_attrs =
            tooltip::TooltipTriggerProps::default().build_trigger_attributes();
        assert!(!tooltip_default_trigger_attrs.contains_key("data-tooltip-trigger"));
        let tooltip_content_no_position_attrs = tooltip::TooltipContentProps {
            position: "",
            ..tooltip::TooltipContentProps::default()
        }
        .build_content_attributes();
        assert!(!tooltip_content_no_position_attrs.contains_key("data-tooltip-position"));

        assert!(
            uploadarea::UploadArea(
                &uploadarea::UploadAreaProps::new()
                    .with_title_content(html! { span { "Custom title" } },),
                html! {}
            )
            .into_string()
            .contains("Custom title")
        );
    }
}
