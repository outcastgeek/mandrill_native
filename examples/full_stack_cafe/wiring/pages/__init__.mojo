"""Public SSR page views (`GET /`, `GET /{lang}`, `GET /{lang}/menu`, `GET /{lang}/login`)."""

from .home import home_view, root_locale_redirect_view
from .login import login_page_view
from .menu import menu_view
