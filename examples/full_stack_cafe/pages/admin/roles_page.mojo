"""Pure-Mojo `effect_html` `AdminRolesPageView` for `GET /{lang}/admin/roles`."""

from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    code,
    div,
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
from ...schemas import AdminRoleItem
from ..theme import UiButton, UiTextInputField, ui_badge, ui_link

comptime _ADMIN_ROLES_API: StaticString = CAFE_ROUTES.path["admin_roles"]()
comptime _ADMIN_ROLES_RENAME_API: StaticString = CAFE_ROUTES.path[
    "admin_roles_rename"
]()
comptime _ADMIN_ROLES_DELETE_API: StaticString = CAFE_ROUTES.path[
    "admin_roles_delete"
]()
comptime _ADMIN_ROLES_CLAIMS_ADD_API: StaticString = CAFE_ROUTES.path[
    "admin_roles_claims_add"
]()
comptime _ADMIN_ROLES_CLAIMS_REMOVE_API: StaticString = CAFE_ROUTES.path[
    "admin_roles_claims_remove"
]()


@fieldwise_init
struct AdminRolesPageView[tr_o: ImmOrigin](HtmlNode):
    """Runtime RBAC role & role-claim management page (`GET /{lang}/admin/roles`)."""

    var tr: CafeTranslator[Self.tr_o]
    var username: String
    var csrf_token: String
    var roles: List[AdminRoleItem]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var csrf = HtmlBuilder.with_csrf(self.csrf_token, "_csrf")
        var has_csrf = self.csrf_token.byte_length() > 0
        var accounts_href = self.tr.path["admin_accounts_page"]()
        frag[
            header(cls="hero-compact")[
                div(cls="section-head mb-0")[
                    div[
                        span(cls="badge badge-ok")[
                            self.tr.t["admin_badge"](arg["user"](self.username))
                        ],
                        h1[self.tr.t["admin_roles_heading"]()],
                        p(cls="muted mb-0")[self.tr.t["admin_roles_desc"]()],
                    ],
                    div(cls="actions")[
                        ui_link(
                            self.tr.t["admin_nav_accounts_btn"](),
                            accounts_href,
                        ),
                    ],
                ],
            ],
            section(id="admin-roles-list", cls="card")[
                div(cls="section-head")[
                    h2[self.tr.t["admin_roles_list_heading"]()],
                    ui_badge(String(len(self.roles))),
                ],
                when(len(self.roles) == 0)[
                    p(cls="muted empty")[self.tr.t["admin_roles_empty"]()],
                ].or_else(
                    ul(cls="order-list")[
                        for_each(
                            self.roles,
                            lambda [bo: MutOrigin, so: MutOrigin](mut w, role) {imm self}: w
                            << li(cls="order-card")[
                                div(cls="order-head")[
                                    strong[role.name],
                                    ui_badge(role.id.copy()),
                                ],
                                p(cls="muted mb-0")[
                                    self.tr.t["admin_role_id_label"](),
                                    ": ",
                                    code[role.id],
                                    " · ",
                                    self.tr.t["admin_role_stamp_label"](),
                                    ": ",
                                    code[role.concurrency_stamp],
                                ],
                            ],
                        ),
                    ]
                ),
            ],
            div(cls="grid-2")[
                section(cls="card")[
                    h2[self.tr.t["admin_create_role_heading"]()],
                    p(cls="muted")[
                        self.tr.t["admin_create_role_desc"](
                            arg["path"](_ADMIN_ROLES_API)
                        )
                    ],
                    form(
                        id="admin-create-role-form",
                        action=_ADMIN_ROLES_API,
                        method="post",
                        cls="form-stack",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_role_name"](),
                            "admin-create-role-name-wrap",
                            placeholder=self.tr.t[
                                "admin_placeholder_role_name"
                            ](),
                            input_id="admin-create-role-name",
                            field_name="name",
                            input_name="name",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_stepup_password"](),
                            "admin-create-role-pw-wrap",
                            placeholder=self.tr.t[
                                "admin_placeholder_stepup_password"
                            ](),
                            input_id="admin-create-role-password",
                            field_name="password",
                            input_name="password",
                            input_type="password",
                            autocomplete="current-password",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_create_role_btn"](),
                            id="admin-create-role-btn",
                            btn_type="submit",
                            variant="solid",
                        ),
                    ],
                ],
                section(cls="card")[
                    h2[self.tr.t["admin_rename_role_heading"]()],
                    p(cls="muted")[
                        self.tr.t["admin_rename_role_desc"](
                            arg["path"](_ADMIN_ROLES_RENAME_API)
                        )
                    ],
                    form(
                        id="admin-rename-role-form",
                        action=_ADMIN_ROLES_RENAME_API,
                        method="post",
                        cls="form-stack",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_role_id"](),
                            "admin-rename-role-id-wrap",
                            input_id="admin-rename-role-id",
                            field_name="role_id",
                            input_name="role_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_new_role_name"](),
                            "admin-rename-role-name-wrap",
                            input_id="admin-rename-role-new-name",
                            field_name="new_name",
                            input_name="new_name",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_concurrency_stamp"](),
                            "admin-rename-role-stamp-wrap",
                            input_id="admin-rename-role-stamp",
                            field_name="concurrency_stamp",
                            input_name="concurrency_stamp",
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_stepup_password"](),
                            "admin-rename-role-pw-wrap",
                            placeholder=self.tr.t[
                                "admin_placeholder_stepup_password"
                            ](),
                            input_id="admin-rename-role-password",
                            field_name="password",
                            input_name="password",
                            input_type="password",
                            autocomplete="current-password",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_rename_role_btn"](),
                            id="admin-rename-role-btn",
                            btn_type="submit",
                            variant="solid",
                        ),
                    ],
                ],
            ],
            div(cls="grid-2")[
                section(cls="card")[
                    h2[self.tr.t["admin_delete_role_heading"]()],
                    p(cls="muted")[
                        self.tr.t["admin_delete_role_desc"](
                            arg["path"](_ADMIN_ROLES_DELETE_API)
                        )
                    ],
                    form(
                        id="admin-delete-role-form",
                        action=_ADMIN_ROLES_DELETE_API,
                        method="post",
                        cls="form-stack",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_role_id"](),
                            "admin-delete-role-id-wrap",
                            input_id="admin-delete-role-id",
                            field_name="role_id",
                            input_name="role_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_concurrency_stamp"](),
                            "admin-delete-role-stamp-wrap",
                            input_id="admin-delete-role-stamp",
                            field_name="concurrency_stamp",
                            input_name="concurrency_stamp",
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_stepup_password"](),
                            "admin-delete-role-pw-wrap",
                            placeholder=self.tr.t[
                                "admin_placeholder_stepup_password"
                            ](),
                            input_id="admin-delete-role-password",
                            field_name="password",
                            input_name="password",
                            input_type="password",
                            autocomplete="current-password",
                            required=True,
                        ),
                        UiButton(
                            self.tr.t["admin_delete_role_btn"](),
                            id="admin-delete-role-btn",
                            btn_type="submit",
                            variant="destructive",
                        ),
                    ],
                ],
                section(cls="card")[
                    h2[self.tr.t["admin_role_claims_heading"]()],
                    p(cls="muted")[
                        self.tr.t["admin_role_claims_desc"](
                            arg["add_path"](_ADMIN_ROLES_CLAIMS_ADD_API),
                            arg["remove_path"](_ADMIN_ROLES_CLAIMS_REMOVE_API),
                        )
                    ],
                    form(
                        id="admin-add-role-claim-form",
                        action=_ADMIN_ROLES_CLAIMS_ADD_API,
                        method="post",
                        cls="form-stack",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_role_id"](),
                            "admin-add-claim-role-id-wrap",
                            input_id="admin-add-claim-role-id",
                            field_name="role_id",
                            input_name="role_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_type"](),
                            "admin-add-claim-type-wrap",
                            input_id="admin-add-claim-type",
                            field_name="claim_type",
                            input_name="claim_type",
                            value="permission",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_value"](),
                            "admin-add-claim-value-wrap",
                            input_id="admin-add-claim-value",
                            field_name="claim_value",
                            input_name="claim_value",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_concurrency_stamp"](),
                            "admin-add-claim-stamp-wrap",
                            input_id="admin-add-claim-stamp",
                            field_name="concurrency_stamp",
                            input_name="concurrency_stamp",
                        ),
                        UiButton(
                            self.tr.t["admin_add_claim_btn"](),
                            id="admin-add-role-claim-btn",
                            btn_type="submit",
                            variant="solid",
                        ),
                    ],
                    form(
                        id="admin-remove-role-claim-form",
                        action=_ADMIN_ROLES_CLAIMS_REMOVE_API,
                        method="post",
                        cls="form-stack mt-4",
                    )[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        UiTextInputField(
                            self.tr.t["admin_field_role_id"](),
                            "admin-remove-claim-role-id-wrap",
                            input_id="admin-remove-claim-role-id",
                            field_name="role_id",
                            input_name="role_id",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_type"](),
                            "admin-remove-claim-type-wrap",
                            input_id="admin-remove-claim-type",
                            field_name="claim_type",
                            input_name="claim_type",
                            value="permission",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_claim_value"](),
                            "admin-remove-claim-value-wrap",
                            input_id="admin-remove-claim-value",
                            field_name="claim_value",
                            input_name="claim_value",
                            required=True,
                        ),
                        UiTextInputField(
                            self.tr.t["admin_field_concurrency_stamp"](),
                            "admin-remove-claim-stamp-wrap",
                            input_id="admin-remove-claim-stamp",
                            field_name="concurrency_stamp",
                            input_name="concurrency_stamp",
                        ),
                        UiButton(
                            self.tr.t["admin_remove_claim_btn"](),
                            id="admin-remove-role-claim-btn",
                            btn_type="submit",
                            variant="destructive",
                        ),
                    ],
                ],
            ],
        ].emit_node(sink)
