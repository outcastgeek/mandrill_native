"""Pure-Mojo `effect_html` `AdminAccountsPageView` for `GET /{lang}/admin/accounts`."""

from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    code,
    div,
    either,
    for_each,
    form,
    frag,
    h1,
    h2,
    header,
    li,
    p,
    section,
    span,
    strong,
    ul,
    when,
)
from mer import arg
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from ...schemas import AdminAccountItem
from ..theme import UiButton, UiTextInputField, ui_badge, ui_link

comptime _ADMIN_ASSIGN_ROLE_API: StaticString = CAFE_ROUTES.path[
    "admin_accounts_roles_assign"
]()
comptime _ADMIN_REVOKE_ROLE_API: StaticString = CAFE_ROUTES.path[
    "admin_accounts_roles_revoke"
]()
comptime _ADMIN_ADD_CLAIM_API: StaticString = CAFE_ROUTES.path[
    "admin_accounts_claims_add"
]()
comptime _ADMIN_REMOVE_CLAIM_API: StaticString = CAFE_ROUTES.path[
    "admin_accounts_claims_remove"
]()


@fieldwise_init
struct AdminAccountsPageView[tr_o: ImmOrigin](HtmlNode):
    """Runtime RBAC account membership & direct claim management page (`GET /{lang}/admin/accounts`)."""

    var tr: CafeTranslator[Self.tr_o]
    var username: String
    var csrf_token: String
    var accounts: List[AdminAccountItem]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var csrf = HtmlBuilder.with_csrf(self.csrf_token, "_csrf")
        var has_csrf = self.csrf_token.byte_length() > 0
        var roles_href = self.tr.path["admin_roles_page"]()
        frag[
            header(cls="hero-compact")[
                div(cls="section-head mb-0")[
                    div[
                        span(cls="badge badge-ok")[
                            self.tr.t["admin_badge"](arg["user"](self.username))
                        ],
                        h1[self.tr.t["admin_accounts_heading"]()],
                        p(cls="muted mb-0")[self.tr.t["admin_accounts_desc"]()],
                    ],
                    div(cls="actions")[
                        ui_link(
                            self.tr.t["admin_nav_roles_btn"](),
                            roles_href,
                        ),
                    ],
                ],
            ],
            section(id="admin-accounts-list", cls="card")[
                div(cls="section-head")[
                    h2[self.tr.t["admin_accounts_list_heading"]()],
                    ui_badge(String(len(self.accounts))),
                ],
                when(len(self.accounts) == 0)[
                    p(cls="muted empty")[self.tr.t["admin_accounts_empty"]()],
                ].or_else(
                    ul(cls="order-list")[
                        for_each(
                            self.accounts,
                            lambda [bo: MutOrigin, so: MutOrigin](mut w, acct) {imm self}: w
                            << li(cls="order-card")[
                                div(cls="order-head")[
                                    strong[acct.username],
                                    either(
                                        acct.locked_out,
                                        ui_badge(
                                            self.tr.t[
                                                "admin_account_locked_badge"
                                            ](),
                                            "badge badge-warn",
                                        ),
                                        ui_badge(
                                            self.tr.t[
                                                "admin_account_active_badge"
                                            ](),
                                            "badge badge-ok",
                                        ),
                                    ),
                                ],
                                p(cls="muted mb-0")[
                                    self.tr.t["admin_field_user_id"](),
                                    ": ",
                                    code[acct.id],
                                    " · ",
                                    self.tr.t["admin_role_stamp_label"](),
                                    ": ",
                                    code[acct.concurrency_stamp],
                                ],
                            ],
                        ),
                    ]
                ),
            ],
            div(cls="grid-2")[
                section(cls="card")[
                    h2[self.tr.t["admin_account_roles_heading"]()],
                    p(cls="muted")[
                        self.tr.t["admin_account_roles_desc"](
                            arg["assign_path"](_ADMIN_ASSIGN_ROLE_API),
                            arg["revoke_path"](_ADMIN_REVOKE_ROLE_API),
                        )
                    ],
                    form(
                        id="admin-assign-role-form",
                        action=_ADMIN_ASSIGN_ROLE_API,
                        method="post",
                        cls="form-stack",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_user_id"](),
                            "admin-assign-user-id-wrap",
                            input_id="admin-assign-user-id",
                            field_name="user_id",
                            input_name="user_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_role_name"](),
                            "admin-assign-role-name-wrap",
                            placeholder=self.tr.t[
                                "admin_placeholder_role_name"
                            ](),
                            input_id="admin-assign-role-name",
                            field_name="role_name",
                            input_name="role_name",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_assign_role_btn"](),
                            id="admin-assign-role-btn",
                            btn_type="submit",
                            variant="solid",
                        ),
                    ],
                    form(
                        id="admin-revoke-role-form",
                        action=_ADMIN_REVOKE_ROLE_API,
                        method="post",
                        cls="form-stack mt-4",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_user_id"](),
                            "admin-revoke-user-id-wrap",
                            input_id="admin-revoke-user-id",
                            field_name="user_id",
                            input_name="user_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_role_name"](),
                            "admin-revoke-role-name-wrap",
                            placeholder=self.tr.t[
                                "admin_placeholder_role_name"
                            ](),
                            input_id="admin-revoke-role-name",
                            field_name="role_name",
                            input_name="role_name",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_revoke_role_btn"](),
                            id="admin-revoke-role-btn",
                            btn_type="submit",
                            variant="destructive",
                        ),
                    ],
                ],
                section(cls="card")[
                    h2[self.tr.t["admin_account_claims_heading"]()],
                    p(cls="muted")[
                        self.tr.t["admin_account_claims_desc"](
                            arg["add_path"](_ADMIN_ADD_CLAIM_API),
                            arg["remove_path"](_ADMIN_REMOVE_CLAIM_API),
                        )
                    ],
                    form(
                        id="admin-add-account-claim-form",
                        action=_ADMIN_ADD_CLAIM_API,
                        method="post",
                        cls="form-stack",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_user_id"](),
                            "admin-add-user-claim-id-wrap",
                            input_id="admin-add-user-claim-id",
                            field_name="user_id",
                            input_name="user_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_type"](),
                            "admin-add-user-claim-type-wrap",
                            input_id="admin-add-user-claim-type",
                            field_name="claim_type",
                            input_name="claim_type",
                            value="permission",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_value"](),
                            "admin-add-user-claim-value-wrap",
                            input_id="admin-add-user-claim-value",
                            field_name="claim_value",
                            input_name="claim_value",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_add_claim_btn"](),
                            id="admin-add-account-claim-btn",
                            btn_type="submit",
                            variant="solid",
                        ),
                    ],
                    form(
                        id="admin-remove-account-claim-form",
                        action=_ADMIN_REMOVE_CLAIM_API,
                        method="post",
                        cls="form-stack mt-4",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_user_id"](),
                            "admin-remove-user-claim-id-wrap",
                            input_id="admin-remove-user-claim-id",
                            field_name="user_id",
                            input_name="user_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_type"](),
                            "admin-remove-user-claim-type-wrap",
                            input_id="admin-remove-user-claim-type",
                            field_name="claim_type",
                            input_name="claim_type",
                            value="permission",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_value"](),
                            "admin-remove-user-claim-value-wrap",
                            input_id="admin-remove-user-claim-value",
                            field_name="claim_value",
                            input_name="claim_value",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_remove_claim_btn"](),
                            id="admin-remove-account-claim-btn",
                            btn_type="submit",
                            variant="destructive",
                        ),
                    ],
                ],
            ],
        ].emit_node(sink)
