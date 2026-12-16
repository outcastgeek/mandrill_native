"""Typed `@ui-sdk/web` custom element tags (`Tag["ui-..."]`) and reusable CMS
UI components for `examples/mer_traversal_cms`.
"""

from std.collections.string import StringSpan
from effect_html import HtmlNode, HtmlSink, Tag, attr, button

# Buttons, Inputs, Fields & Selects
comptime ui_button = Tag["ui-button"]()
comptime ui_input = Tag["ui-input"]()
comptime ui_textarea = Tag["ui-textarea"]()
comptime ui_password_input = Tag["ui-password-input"]()
comptime ui_password_input_toggle = Tag["ui-password-input-toggle"]()
comptime ui_switch = Tag["ui-switch"]()
comptime ui_switch_thumb = Tag["ui-switch-thumb"]()
comptime ui_field = Tag["ui-field"]()
comptime ui_field_label = Tag["ui-field-label"]()
comptime ui_select = Tag["ui-select"]()
comptime ui_select_trigger = Tag["ui-select-trigger"]()
comptime ui_select_value = Tag["ui-select-value"]()
comptime ui_select_content = Tag["ui-select-content"]()
comptime ui_select_item = Tag["ui-select-item"]()

# Tree & Toolbar
comptime ui_tree = Tag["ui-tree"]()
comptime ui_tree_item = Tag["ui-tree-item"]()
comptime ui_tree_item_label = Tag["ui-tree-item-label"]()
comptime ui_tree_item_indicator = Tag["ui-tree-item-indicator"]()
comptime ui_tree_group = Tag["ui-tree-group"]()
comptime ui_toolbar = Tag["ui-toolbar"]()
comptime ui_toolbar_link = Tag["ui-toolbar-link"]()
comptime ui_toolbar_separator = Tag["ui-toolbar-separator"]()

# Tabs & Timeline
comptime ui_tabs = Tag["ui-tabs"]()
comptime ui_tabs_list = Tag["ui-tabs-list"]()
comptime ui_tabs_tab = Tag["ui-tabs-tab"]()
comptime ui_tabs_panel = Tag["ui-tabs-panel"]()
comptime ui_timeline = Tag["ui-timeline"]()
comptime ui_timeline_item = Tag["ui-timeline-item"]()
comptime ui_timeline_marker = Tag["ui-timeline-marker"]()
comptime ui_timeline_connector = Tag["ui-timeline-connector"]()
comptime ui_timeline_title = Tag["ui-timeline-title"]()
comptime ui_timeline_time = Tag["ui-timeline-time"]()
comptime ui_timeline_description = Tag["ui-timeline-description"]()

# Dialogs, Alert Dialogs & Toasts
comptime ui_dialog = Tag["ui-dialog"]()
comptime ui_dialog_trigger = Tag["ui-dialog-trigger"]()
comptime ui_dialog_backdrop = Tag["ui-dialog-backdrop"]()
comptime ui_dialog_content = Tag["ui-dialog-content"]()
comptime ui_dialog_title = Tag["ui-dialog-title"]()
comptime ui_dialog_description = Tag["ui-dialog-description"]()
comptime ui_dialog_close = Tag["ui-dialog-close"]()
comptime ui_alert_dialog = Tag["ui-alert-dialog"]()
comptime ui_alert_dialog_trigger = Tag["ui-alert-dialog-trigger"]()
comptime ui_alert_dialog_backdrop = Tag["ui-alert-dialog-backdrop"]()
comptime ui_alert_dialog_content = Tag["ui-alert-dialog-content"]()
comptime ui_alert_dialog_title = Tag["ui-alert-dialog-title"]()
comptime ui_alert_dialog_description = Tag["ui-alert-dialog-description"]()
comptime ui_alert_dialog_close = Tag["ui-alert-dialog-close"]()
comptime ui_toast_region = Tag["ui-toast-region"]()
comptime ui_toast = Tag["ui-toast"]()
comptime ui_toast_title = Tag["ui-toast-title"]()
comptime ui_toast_description = Tag["ui-toast-description"]()


@fieldwise_init
struct CmsAclSelect[vo: ImmOrigin](HtmlNode):
    """Reusable Access Policy `<ui-field>` + `<ui-select>` used by Create & Edit forms.
    """

    var elem_id: StaticString
    var default_val: StringSpan[Self.vo]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_field[
            ui_field_label["Access Policy"],
            ui_select(attr["default-value"](self.default_val), id=self.elem_id)[
                ui_select_trigger[button(type="button")[ui_select_value()]],
                ui_select_content(hidden=True)[
                    ui_select_item(value="public")["Public"],
                    ui_select_item(value="members")["Members"],
                    ui_select_item(value="admin_only")["Admin only"],
                ],
            ],
        ].emit_node(sink)
