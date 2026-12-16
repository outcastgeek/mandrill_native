"""Customer Account Registration card `HtmlNode` using `@ui-sdk/web` Field & Password Input."""

from effect_html import HtmlNode, HtmlSink, div, form, h2, p
from mer import arg
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from ..theme import StatusBanner, UiButton, UiPasswordField, UiTextInputField

comptime _REGISTER_API_PATH = CAFE_ROUTES.path["register"]()


@fieldwise_init
struct RegisterCardNode[tr_o: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        div(cls="auth-panel")[
            h2[self.tr.t["auth_register_heading"]()],
            p(cls="muted")[
                self.tr.t["auth_register_desc"](arg["path"](_REGISTER_API_PATH))
            ],
            form(id="register-form", cls="form-stack")[
                UiTextInputField(
                    self.tr.t["auth_reg_username_label"](),
                    "reg-username-wrap",
                    input_id="reg-username",
                    field_name="username",
                    input_name="username",
                    autocomplete="username",
                    placeholder=self.tr.t["auth_reg_username_placeholder"](),
                    required=True,
                ),
                UiPasswordField(
                    self.tr.t["auth_reg_password_label"](),
                    "reg-password-wrap",
                    "reg-password",
                    "new-password",
                    self.tr.t["auth_reg_password_placeholder"](),
                    self.tr.t["auth_reg_password_toggle_aria"](),
                ),
                div(cls="actions")[
                    UiButton(
                        self.tr.t["auth_reg_submit_btn"](),
                        id="reg-submit-btn",
                        btn_type="submit",
                        variant="solid",
                        focusable_when_disabled=True,
                    ),
                ],
            ],
            StatusBanner("register-status"),
        ].emit_node(sink)
