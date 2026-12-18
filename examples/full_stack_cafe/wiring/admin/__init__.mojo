"""Runtime RBAC administration views (`/admin/roles*`, `/admin/accounts*`, `/{lang}/admin/{roles,accounts}`)."""

from .accounts import (
    admin_add_account_claim_view,
    admin_assign_account_role_view,
    admin_list_accounts_view,
    admin_remove_account_claim_view,
    admin_revoke_account_role_view,
)
from .pages import admin_accounts_page_view, admin_roles_page_view
from .roles import (
    admin_add_role_claim_view,
    admin_create_role_view,
    admin_delete_role_view,
    admin_list_roles_view,
    admin_remove_role_claim_view,
    admin_rename_role_view,
)
