"""Sign-In form card `HtmlNode` with `@ui-sdk/web` Field, Input, Password Input, and Button."""

from effect_html import HtmlNode, HtmlSink, code, div, form, h2, h3, p
from mer import arg
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from ..theme import StatusBanner, UiButton, UiPasswordField, UiTextInputField

comptime _LOGIN_API_PATH = CAFE_ROUTES.path["login"]()


@fieldwise_init
struct SigninCardNode[tr_o: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        div(cls="auth-panel")[
            h2[self.tr.t["nav_login"]()],
            p(cls="muted")[
                self.tr.t["auth_signin_desc"](arg["path"](_LOGIN_API_PATH))
            ],
            form(id="login-form", cls="form-stack")[
                UiTextInputField(
                    self.tr.t["auth_signin_username_label"](),
                    "login-username-wrap",
                    input_id="login-username",
                    field_name="username",
                    input_name="username",
                    autocomplete="username",
                    placeholder="cafe_operator",
                    required=True,
                ),
                UiPasswordField(
                    self.tr.t["auth_signin_password_label"](),
                    "login-password-wrap",
                    "login-password",
                    "current-password",
                    self.tr.t["auth_signin_password_placeholder"](),
                    self.tr.t["auth_signin_password_toggle_aria"](),
                ),
                div(cls="actions")[
                    UiButton(
                        self.tr.t["nav_login"](),
                        id="login-submit-btn",
                        btn_type="submit",
                        variant="solid",
                        focusable_when_disabled=True,
                    ),
                    UiButton(
                        self.tr.t["auth_fill_demo_btn"](), id="fill-demo-btn"
                    ),
                ],
            ],
            StatusBanner("login-status"),
            div(cls="callout")[
                h3[self.tr.t["auth_demo_callout_heading"]()],
                p(cls="muted mb-0")[
                    self.tr.t["auth_demo_callout_prefix"](),
                    code["customer"],
                    " + ",
                    code["operator"],
                    self.tr.t["auth_demo_callout_roles_suffix"](),
                    code["cafe_operator"],
                    " / ",
                    code["CafeOperator-2026!"],
                ],
            ],
        ].emit_node(sink)
