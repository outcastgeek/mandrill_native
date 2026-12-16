"""Identity HTTP views (`POST /identity/register`, `/login`, `/logout`, `GET /identity/csrf`)."""

from .csrf import csrf_view
from .login import login_view
from .logout import logout_view
from .register import register_view
