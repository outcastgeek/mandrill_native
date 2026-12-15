//! Media workbench production over the canonical dashboard values and consumer store.
use super::{media_kind_label, media_status_label, view_text};
use crate::{
    commands::InputBytes,
    dashboards::{
        ContentDashboardPageVM, ContentDashboardShellVM, DASHBOARD_LAYOUT_MEDIA_WORKBENCH,
        DASHBOARD_ROW_BADGE_VARIANT_OUTLINE, DASHBOARD_ROW_BADGE_VARIANT_SECONDARY,
        DASHBOARD_STAT_ICON_CHECK, DASHBOARD_STAT_ICON_DRAFT, DASHBOARD_STAT_ICON_MEDIA,
        DASHBOARD_STAT_ICON_SETTINGS, DashboardFilterChipVM, DashboardLayout,
        DashboardListSectionVM, DashboardPaginationVM, DashboardRowActionVM, DashboardRowBadgeVM,
        DashboardRowBadgeVariant, DashboardRowVM, DashboardSearchOptions, DashboardSearchVM,
        DashboardStatIcon, DashboardStatVM, DashboardSummaryRowVM, DashboardSummarySectionVM,
        DashboardToolSectionVM, dashboard_search_query_value, new_dashboard_search_vm,
    },
    definitions::SharedList,
    media::{
        assets::{
            MediaAssetRecord, MediaAssetStore, media_asset_display_name, media_asset_preview_url,
        },
        surface::MediaQuery,
    },
};
use effect::{Effect, effect, effect_sync};
use effect_server::{Reply, Request};
use std::sync::Arc;

/// Effectful request-bound source of a dashboard projection.
type DashboardRequestBuilder<A, E, R> = Arc<dyn Fn(&Request) -> Effect<A, E, R> + Send + Sync>;

/// Dashboard authorization callback returning an optional early denial reply.
type MediaDashboardAccessGuard<E, R> = DashboardRequestBuilder<Option<Reply<E, R>>, E, R>;

/// Publish a composed content dashboard projection as a native reply.
type DashboardReplyRenderer<E, R> =
    Arc<dyn Fn(&Request, ContentDashboardPageVM) -> Effect<Reply<E, R>, E, R> + Send + Sync>;

/// Stable statistic key for all media assets.
pub const MEDIA_DASHBOARD_STAT_TOTAL: &str = "media-total";
/// Stable statistic key for ready media assets.
pub const MEDIA_DASHBOARD_STAT_READY: &str = "media-ready";
/// Stable statistic key for draft media assets.
pub const MEDIA_DASHBOARD_STAT_DRAFTS: &str = "media-drafts";
/// Stable statistic key for archived media assets.
pub const MEDIA_DASHBOARD_STAT_ARCHIVED: &str = "media-archived";
/// Default query parameter carrying the selected recent-media page.
pub const MEDIA_DASHBOARD_DEFAULT_PAGE_PARAM: &str = "page";
/// Observe a recoverable store failure with its operation label.
pub type DashboardErrorReporter<E> = Arc<dyn Fn(&str, &E) + Send + Sync>;
/// Translate dashboard keys with optional request context and ordered string arguments.
pub type TranslateDashboardTextFunc =
    Arc<dyn Fn(Option<&Request>, &str, &[String]) -> String + Send + Sync>;
/// Format an asset timestamp for dashboard metadata.
pub type FormatDashboardDateFunc = Arc<dyn Fn(i64) -> String + Send + Sync>;
/// Resolve a dashboard action destination from an asset record.
pub type MediaDashboardRecordHref = Arc<dyn Fn(&MediaAssetRecord) -> String + Send + Sync>;

/// Store, query, translation, and row action dependencies for media dashboard production.
pub struct MediaDashboardPageOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional request supplying search, filter, pagination, and translation context.
    pub request: Option<Request>,
    /// Optional consumer store used for recent rows and count queries.
    pub store: Option<Arc<dyn MediaAssetStore<E, R>>>,
    /// Query parameter selecting the recent-media page.
    pub page_param: String,
    /// Recent-media items per page (must be strictly positive).
    pub page_size: i64,
    /// Configured library navigation destination.
    pub library_href: String,
    /// Optional resolver for an asset edit destination.
    pub edit_href: Option<MediaDashboardRecordHref>,
    /// Optional resolver for an asset delete destination.
    pub delete_href: Option<MediaDashboardRecordHref>,
    /// Prepared search state supplemented with canonical defaults during page construction.
    pub search: DashboardSearchVM,
    /// Optional translation callback accepting ordered arguments.
    pub translate_text: Option<TranslateDashboardTextFunc>,
    /// Optional request-aware translation lookup for kind/status labels.
    pub translate_key: Option<crate::localization::TranslateKeyFunc<Request>>,
    /// Optional timestamp formatter for row metadata.
    pub format_date: Option<FormatDashboardDateFunc>,
    /// Optional observer of recoverable store failures.
    pub report_error: Option<DashboardErrorReporter<E>>,
}
#[derive(Clone, Default)]
/// Media dashboard content before composition with the management page shell.
pub struct MediaDashboardPageVM {
    /// Prepared search state supplemented with canonical defaults during page construction.
    pub search: DashboardSearchVM,
    /// Count-backed status and kind filter chip projections.
    pub filters: Vec<DashboardFilterChipVM>,
    /// Grid classes selected for the statistic cards.
    pub stats_grid_class: String,
    /// Total, ready, draft, and archived asset statistic projections.
    pub stats: Vec<DashboardStatVM>,
    /// Paginated recent-media rows and their empty state.
    pub recent: DashboardListSectionVM,
    /// Counts grouped by media kind.
    pub summary: DashboardSummarySectionVM,
    /// Title and actions for the library tools area.
    pub tools: DashboardToolSectionVM,
}
/// Resolve a trimmed translation key, falling back to the key when translation is absent or blank.
fn translated(
    request: Option<&Request>,
    translate: Option<&TranslateDashboardTextFunc>,
    key: &str,
    args: &[String],
) -> String {
    let key = key.trim();
    if key.is_empty() {
        return String::new();
    }
    let value = translate.map_or_else(
        || {
            args.first().map_or_else(
                || key.to_owned(),
                |value| {
                    crate::text_format::format_one_string(key, value, usize::MAX)
                        .unwrap_or_else(|_| key.to_owned())
                },
            )
        },
        |translate| translate(request, key, args),
    );
    if value.trim().is_empty() {
        key.to_owned()
    } else {
        value.trim().into()
    }
}
/// Read the store result count, reporting recoverable failures and yielding zero when data is unavailable.
pub fn count_media_assets<E: Send + 'static, R: Send + Sync + 'static>(
    store: Option<Arc<dyn MediaAssetStore<E, R>>>,
    query: MediaQuery,
    report: Option<DashboardErrorReporter<E>>,
) -> Effect<i64, E, R> {
    effect! {let store=store.clone();let query=query.clone();let report=report.clone();
        match store{None=>0,Some(store)=>match effect! { either; program: store.list(query), }?{
            Ok(result)=>result.map_or(0, |result|result.total),Err(error)=>{if let Some(report)=report{report("count media assets",&error);}0}
        }}
    }
}
/// Read a positive page number from the selected query parameter, defaulting to page one when absent.
fn request_page(request: Option<&Request>, param: &str) -> Result<i64, crate::media::MediaError> {
    let Some(request) = request else {
        return Ok(1);
    };
    let raw = crate::queries::request_query_value(request, param);
    if raw.is_empty() {
        return Ok(1);
    }
    let text = raw.to_str().map_err(|_| {
        crate::media::MediaError::InvalidPage(crate::byte_text::encoding_text(raw.as_bytes()))
    })?;
    let parsed = text
        .parse::<i64>()
        .map_err(|_| crate::media::MediaError::InvalidPage(text.to_owned()))?;
    if parsed <= 0 {
        return Err(crate::media::MediaError::InvalidPage(text.to_owned()));
    }
    Ok(parsed)
}
/// Compute ceiling page count, validating positive page size and non-negative totals.
fn pages(total: i64, size: i64) -> Result<i64, crate::media::MediaError> {
    if size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(size));
    }
    if total < 0 {
        return Err(crate::media::MediaError::InvalidPagination(
            "total count cannot be negative",
        ));
    }
    if total == 0 {
        Ok(1)
    } else {
        (total / size)
            .checked_add(i64::from(total % size != 0))
            .ok_or(crate::media::MediaError::Overflow("dashboard page count"))
    }
}
/// Merge base/request query state, replace pagination or filter selection, and retain the base fragment.
fn build_href(
    request: Option<&Request>,
    base: &str,
    page_param: &str,
    filter: Option<(&str, &str)>,
    page: Option<i64>,
) -> String {
    let base = if base.trim().is_empty() {
        request.map_or_default(|request| request.uri().path())
    } else {
        base.trim()
    };
    if base.is_empty() {
        return String::new();
    }
    if !crate::media::assets::media_url_is_valid(base) {
        return base.into();
    }
    let encoded_base =
        crate::content::encode_reference_url(base).unwrap_or_else(|| base.to_owned());
    let base = encoded_base.as_str();
    let (without_fragment, fragment) = base
        .split_once('#')
        .map_or((base, None), |(head, tail)| (head, Some(tail)));
    let (path, query) = without_fragment
        .split_once('?')
        .unwrap_or((without_fragment, ""));
    let mut values = request.map_or_default(crate::queries::request_query_map);
    for (key, value) in effect_server::decode_url_encoded_pairs_partial(query.as_bytes()).values {
        values.insert(
            key.into(),
            value.into_iter().map(InputBytes::from).collect(),
        );
    }
    if let Some(page) = page {
        values.insert(page_param.into(), vec![page.to_string().into()]);
    } else {
        values.remove(page_param.as_bytes());
        values.remove(b"status".as_slice());
        values.remove(b"kind".as_slice());
        if let Some((key, value)) = filter
            && !key.is_empty()
        {
            values.insert(key.into(), vec![value.into()]);
        }
    }
    let mut target = crate::queries::append_encoded_query(path, &values);
    if query.is_empty()
        && without_fragment.ends_with('?')
        && without_fragment
            .bytes()
            .filter(|byte| *byte == b'?')
            .count()
            == 1
        && values.is_empty()
    {
        target.push('?');
    }
    if let Some(fragment) = fragment {
        target.push('#');
        target.push_str(fragment);
    }
    target
}
/// Build a dashboard page destination, using the default page parameter when its name is blank.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPage`] when `page <= 0`.
pub fn media_dashboard_page_href(
    request: Option<&Request>,
    base: &str,
    param: &str,
    page: i64,
) -> Result<String, crate::media::MediaError> {
    if page <= 0 {
        return Err(crate::media::MediaError::InvalidPage(page.to_string()));
    }
    Ok(build_href(
        request,
        base,
        if param.trim().is_empty() {
            "page"
        } else {
            param
        },
        None,
        Some(page),
    ))
}

#[derive(Default)]
struct MediaDashboardRowLabels {
    edit: Option<String>,
    delete: Option<String>,
    delete_confirm: Option<String>,
    open_source: Option<String>,
}

struct MediaDashboardRowContext<'a> {
    request: Option<&'a Request>,
    translate: Option<&'a TranslateDashboardTextFunc>,
    translate_key: Option<&'a crate::localization::TranslateKeyFunc<Request>>,
    format: Option<&'a FormatDashboardDateFunc>,
    edit: Option<&'a MediaDashboardRecordHref>,
    delete: Option<&'a MediaDashboardRecordHref>,
    labels: MediaDashboardRowLabels,
}

impl MediaDashboardRowContext<'_> {
    fn cached_label<'a>(
        slot: &'a mut Option<String>,
        request: Option<&Request>,
        translate: Option<&TranslateDashboardTextFunc>,
        key: &str,
    ) -> &'a str {
        slot.get_or_insert_with(|| translated(request, translate, key, &[]))
            .as_str()
    }

    fn build_actions(
        &mut self,
        title_href: &str,
        delete_href: String,
        url_text: &str,
        has_url: bool,
    ) -> Vec<DashboardRowActionVM> {
        let mut actions = Vec::with_capacity(
            usize::from(!title_href.is_empty())
                + usize::from(!delete_href.is_empty())
                + usize::from(has_url),
        );
        if !title_href.is_empty() {
            actions.push(DashboardRowActionVM {
                kind: "edit".into(),
                label: Self::cached_label(
                    &mut self.labels.edit,
                    self.request,
                    self.translate,
                    "common.edit",
                )
                .to_owned(),
                href: title_href.to_owned(),
                ..Default::default()
            });
        }
        if !delete_href.is_empty() {
            let label = Self::cached_label(
                &mut self.labels.delete,
                self.request,
                self.translate,
                "common.delete",
            )
            .to_owned();
            let confirm_message = Self::cached_label(
                &mut self.labels.delete_confirm,
                self.request,
                self.translate,
                "media.list.delete_confirm",
            )
            .to_owned();
            actions.push(DashboardRowActionVM {
                kind: "delete".into(),
                label,
                href: delete_href,
                confirm_message,
            });
        }
        if has_url {
            actions.push(DashboardRowActionVM {
                kind: "external-link".into(),
                label: Self::cached_label(
                    &mut self.labels.open_source,
                    self.request,
                    self.translate,
                    "contentmgmt.media_dashboard.open_source",
                )
                .to_owned(),
                href: url_text.to_owned(),
                ..Default::default()
            });
        }
        actions
    }
}

#[must_use]
/// Project an asset into a preview row with normalized kind/status badges and available edit/delete/source actions.
pub fn media_dashboard_row(
    request: Option<&Request>,
    item: &MediaAssetRecord,
    translate: Option<&TranslateDashboardTextFunc>,
    translate_key: Option<&crate::localization::TranslateKeyFunc<Request>>,
    format: Option<&FormatDashboardDateFunc>,
    edit: Option<&MediaDashboardRecordHref>,
    delete: Option<&MediaDashboardRecordHref>,
) -> DashboardRowVM {
    let mut context = MediaDashboardRowContext {
        request,
        translate,
        translate_key,
        format,
        edit,
        delete,
        labels: MediaDashboardRowLabels::default(),
    };
    media_dashboard_row_with_context(&mut context, item)
}

fn media_dashboard_row_with_context(
    context: &mut MediaDashboardRowContext<'_>,
    item: &MediaAssetRecord,
) -> DashboardRowVM {
    let id_blank = item.id.trim().is_empty();
    let title_href = if id_blank {
        String::new()
    } else {
        context
            .edit
            .map_or_default(|resolve| resolve(item).trim().to_owned())
    };
    let delete_href = if id_blank {
        String::new()
    } else {
        context
            .delete
            .map_or_default(|resolve| resolve(item).trim().to_owned())
    };
    let meta_text =
        dashboard_row_metadata(context.request, item, context.translate, context.format);
    let preview_url = view_text(media_asset_preview_url(item, "image", None));
    let (kind_label, status_label) = context.request.map_or_else(
        || {
            (
                format!(
                    "media.kind.{}",
                    crate::media::assets::normalize_media_kind(&item.kind)
                ),
                format!(
                    "media.status.{}",
                    crate::media::assets::normalize_media_status(&item.status)
                ),
            )
        },
        |request| {
            (
                media_kind_label(context.translate_key, request, &item.kind),
                media_status_label(context.translate_key, request, &item.status),
            )
        },
    );
    let badges = vec![
        DashboardRowBadgeVM {
            label: kind_label,
            variant: DashboardRowBadgeVariant(DASHBOARD_ROW_BADGE_VARIANT_OUTLINE.into()),
        },
        DashboardRowBadgeVM {
            label: status_label,
            variant: DashboardRowBadgeVariant(DASHBOARD_ROW_BADGE_VARIANT_SECONDARY.into()),
        },
    ];
    let trimmed_url = item.url.trim();
    let has_url = !trimmed_url.is_empty();
    let url_text = view_text(trimmed_url);
    let actions = context.build_actions(&title_href, delete_href, &url_text, has_url);
    let display_name = view_text(media_asset_display_name(item));
    let trimmed_alt = item.alt.trim();
    let preview_alt = if trimmed_alt.is_empty() {
        display_name.clone()
    } else {
        view_text(trimmed_alt)
    };
    DashboardRowVM {
        title: display_name,
        title_href,
        secondary_text: url_text,
        meta_text,
        preview_url,
        preview_alt,
        preview_kind: item.kind.trim().into(),
        badges: Some(SharedList::new(badges)),
        actions: Some(SharedList::new(actions)),
        ..Default::default()
    }
}
/// Join a nonblank provider and optional formatted update date using a middle-dot separator.
fn dashboard_row_metadata(
    request: Option<&Request>,
    item: &MediaAssetRecord,
    translate: Option<&TranslateDashboardTextFunc>,
    format: Option<&FormatDashboardDateFunc>,
) -> String {
    let provider = view_text(item.provider.trim());
    let updated = if item.updated_at > 0
        && let Some(format) = format
    {
        let date = format(item.updated_at);
        let trimmed_date = date.trim();
        if trimmed_date.is_empty() {
            None
        } else {
            let label = translated(
                request,
                translate,
                "contentmgmt.media_dashboard.updated_on",
                &[trimmed_date.into()],
            );
            (!label.trim().is_empty()).then_some(label)
        }
    } else {
        None
    };
    match (provider.trim().is_empty(), updated) {
        (true, None) => String::new(),
        (false, None) => provider,
        (true, Some(updated)) => updated,
        (false, Some(updated)) => format!("{provider} · {updated}"),
    }
}
#[must_use]
/// Project asset records into dashboard rows in their supplied order.
pub fn media_dashboard_rows(
    request: Option<&Request>,
    items: &[MediaAssetRecord],
    translate: Option<&TranslateDashboardTextFunc>,
    translate_key: Option<&crate::localization::TranslateKeyFunc<Request>>,
    format: Option<&FormatDashboardDateFunc>,
    edit: Option<&MediaDashboardRecordHref>,
    delete: Option<&MediaDashboardRecordHref>,
) -> Vec<DashboardRowVM> {
    let mut context = MediaDashboardRowContext {
        request,
        translate,
        translate_key,
        format,
        edit,
        delete,
        labels: MediaDashboardRowLabels::default(),
    };
    items
        .iter()
        .map(|item| media_dashboard_row_with_context(&mut context, item))
        .collect()
}

/// Supplement prepared search state with canonical media-dashboard defaults.
fn prepare_dashboard_search(
    request: Option<&Request>,
    mut search: DashboardSearchVM,
    t: &impl Fn(&str) -> String,
) -> DashboardSearchVM {
    if search.value.trim().is_empty() {
        search.value = crate::dashboards::dashboard_search_query_value(request);
    }
    if search.name.trim().is_empty() {
        search.name = "search".into();
    }
    if search.id.trim().is_empty() {
        search.id = "media-dashboard-search".into();
    }
    if search.form_id.trim().is_empty() {
        search.form_id = format!("{}-form", search.id);
    }
    if search.placeholder.trim().is_empty() {
        search.placeholder = t("contentmgmt.media_dashboard.search_placeholder");
    }
    if search.aria_label.trim().is_empty() {
        search.aria_label.clone_from(&search.placeholder);
    }
    if search.shortcut_label.trim().is_empty() {
        search.shortcut_label = t("common.search_shortcut");
    }
    if search.action.trim().is_empty() {
        search.action = request.map_or_default(|request| request.uri().path().trim().to_owned());
    }
    search.enabled = search.enabled || !search.action.trim().is_empty();
    search
}

/// Count media assets across the canonical dashboard status cards.
fn build_media_dashboard_stats<E: Send + 'static, R: Send + Sync + 'static>(
    options: Arc<MediaDashboardPageOptions<E, R>>,
    translate: impl Fn(&str) -> String + Send + Sync + 'static,
) -> Effect<Vec<DashboardStatVM>, E, R> {
    effect::effect_for_each! {
        values: vec![
            (MEDIA_DASHBOARD_STAT_TOTAL, "", "contentmgmt.media_dashboard.total", DASHBOARD_STAT_ICON_MEDIA),
            (MEDIA_DASHBOARD_STAT_READY, "ready", "contentmgmt.media_dashboard.ready", DASHBOARD_STAT_ICON_CHECK),
            (MEDIA_DASHBOARD_STAT_DRAFTS, "draft", "contentmgmt.media_dashboard.drafts", DASHBOARD_STAT_ICON_DRAFT),
            (MEDIA_DASHBOARD_STAT_ARCHIVED, "archived", "contentmgmt.media_dashboard.archived", DASHBOARD_STAT_ICON_SETTINGS),
        ],
        body: move |(key, status, label, icon): (&str, &str, &str, &str)| {
            let label = translate(label);
            effect::effect_map! {
                program: count_media_assets(
                    options.store.clone(),
                    MediaQuery { status: status.into(), limit: 1, ..Default::default() },
                    options.report_error.clone(),
                ),
                map: move |count| DashboardStatVM {
                    key: key.into(),
                    label: label.clone(),
                    value: count.to_string(),
                    icon: DashboardStatIcon(icon.into()),
                },
            }
        },
    }
}

/// Count media assets across the canonical media-kind summary rows.
fn build_media_dashboard_summary<E: Send + 'static, R: Send + Sync + 'static>(
    options: Arc<MediaDashboardPageOptions<E, R>>,
    translate: impl Fn(&str) -> String + Send + Sync + 'static,
) -> Effect<Vec<DashboardSummaryRowVM>, E, R> {
    effect::effect_for_each! {
        values: vec!["image", "video", "document"],
        body: move |kind: &str| {
            let label = translate(&format!("media.kind.{kind}"));
            effect::effect_map! {
                program: count_media_assets(
                    options.store.clone(),
                    MediaQuery { kind: kind.into(), limit: 1, ..Default::default() },
                    options.report_error.clone(),
                ),
                map: move |count| DashboardSummaryRowVM {
                    label: label.clone(),
                    value: count.to_string(),
                },
            }
        },
    }
}

/// Load recent media and count-backed statistics, filters, and type summaries, reporting recoverable store failures.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] when `options.page_size <= 0`,
/// [`crate::media::MediaError::InvalidPage`] when the request page parameter is invalid or `<= 0`, or
/// [`crate::media::MediaError::Overflow`] when `(page - 1) * page_size` overflows `i64`.
pub fn build_media_dashboard_page<E: Send + 'static, R: Send + Sync + 'static>(
    options: MediaDashboardPageOptions<E, R>,
) -> Result<Effect<MediaDashboardPageVM, E, R>, crate::media::MediaError> {
    if options.page_size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(options.page_size));
    }
    let page_size = options.page_size;
    let param = if options.page_param.trim().is_empty() {
        "page".to_owned()
    } else {
        options.page_param.trim().to_owned()
    };
    let page = request_page(options.request.as_ref(), &param)?;
    let offset = (page - 1)
        .checked_mul(page_size)
        .ok_or(crate::media::MediaError::Overflow("dashboard query offset"))?;
    let options = Arc::new(options);
    Ok(
        effect! {let options=options.clone();let param=param.clone();
            let request=options.clone();
            let translate_request=options.clone();let translate=options.translate_text.clone();
            let t=move |key:&str|translated(translate_request.request.as_ref(),translate.as_ref(),key,&[]);
            let search=prepare_dashboard_search(request.request.as_ref(),options.search.clone(),&t);
            let status=request.request.as_ref().map_or_default(|request|crate::queries::request_query_value(request,"status"));let kind=request.request.as_ref().map_or_default(|request|crate::queries::request_query_value(request,"kind"));
            let report_recent = options.report_error.clone();
            let recent=match options.store.clone(){None=>None,Some(store)=>match effect! { either; program: store.list(MediaQuery{search:search.value.trim(),status:status.trim(),kind:kind.trim(),limit:page_size,offset,..Default::default()}), }?{
                Ok(result)=>result,Err(error)=>{if let Some(report)=&report_recent{report("list recent media",&error);}None}
            }};
            let filter_items = if request.request.is_some() {
                vec![
                    ("", "", "contentmgmt.media_dashboard.view_all"),
                    ("status", "ready", "contentmgmt.media_dashboard.ready"),
                    ("status", "draft", "contentmgmt.media_dashboard.drafts"),
                    ("status", "archived", "contentmgmt.media_dashboard.archived"),
                    ("kind", "image", "media.kind.image"),
                    ("kind", "video", "media.kind.video"),
                    ("kind", "document", "media.kind.document"),
                ]
            } else {
                Vec::new()
            };
            let filter_text = t.clone();
            let filter_request = options.clone();
            let filter_action = search.action.clone();
            let filter_param = param.clone();
            let filter_options = options.clone();
            let filters = effect::effect_for_each! {
                values: filter_items,
                body: move |(key, value, label): (&str, &str, &str)| {
                    let label = filter_text(label);
                    let href = build_href(filter_request.request.as_ref(), &filter_action, &filter_param, Some((key, value)), None);
                    let active = match key {
                        "status" => status.as_bytes().eq_ignore_ascii_case(value.as_bytes()),
                        "kind" => kind.as_bytes().eq_ignore_ascii_case(value.as_bytes()),
                        _ => status.is_empty() && kind.is_empty(),
                    };
                    let query = MediaQuery {
                        status: if key == "status" { value.into() } else { InputBytes::default() },
                        kind: if key == "kind" { value.into() } else { InputBytes::default() },
                        limit: 1,
                        ..Default::default()
                    };
                    effect::effect_map! {
                        program: count_media_assets(filter_options.store.clone(), query, filter_options.report_error.clone()),
                        map: move |count| DashboardFilterChipVM { label: label.clone(), href: href.clone(), active, count: count.to_string() },
                    }
                },
            }?;
            let stats = build_media_dashboard_stats(options.clone(), t.clone())?;
            let total_pages = match pages(recent.as_ref().map_or(0, |result| result.total), page_size) {
                Ok(total_pages) => total_pages,
                Err(error) => effect::effect_die! { defect: effect::Defect::new(error.to_string()), }?,
            };
            let recent_section=DashboardListSectionVM{title:t("media.list.title"),empty_title:t("contentmgmt.media_dashboard.empty_title"),empty_description:t("contentmgmt.media_dashboard.empty_description"),pagination:DashboardPaginationVM{base_href:search.action.clone(),page_param:param,current_page:page,total_pages},
                rows:recent.as_ref().filter(|result|!result.items.is_empty()).map(|result|SharedList::new(media_dashboard_rows(request.request.as_ref(),&result.items,options.translate_text.as_ref(),options.translate_key.as_ref(),options.format_date.as_ref(),options.edit_href.as_ref(),options.delete_href.as_ref()))),..Default::default()};
            let summary_title = t("contentmgmt.media_dashboard.media_types");
            let summary = build_media_dashboard_summary(options.clone(), t.clone())?;
            MediaDashboardPageVM{search,filters,stats_grid_class:"grid grid-cols-2 gap-4 lg:grid-cols-4".into(),stats,recent:recent_section,
                summary:DashboardSummarySectionVM{title:summary_title,rows:Some(SharedList::new(summary))},tools:DashboardToolSectionVM{title:t("contentmgmt.media_dashboard.library_tools"),..Default::default()}}
        },
    )
}
#[must_use]
/// Combine media content with shell metadata/actions using the media workbench layout.
pub fn build_media_content_dashboard_page(
    shell: ContentDashboardShellVM,
    page: MediaDashboardPageVM,
) -> ContentDashboardPageVM {
    ContentDashboardPageVM {
        layout: DashboardLayout(DASHBOARD_LAYOUT_MEDIA_WORKBENCH.into()),
        page_meta: shell.page_meta,
        header_actions: shell.header_actions,
        search: page.search,
        filters: Some(SharedList::new(page.filters)),
        stats_grid_class: page.stats_grid_class,
        stats: Some(SharedList::new(page.stats)),
        primary_section: page.recent,
        summary_section: page.summary,
        tool_section: DashboardToolSectionVM {
            title: page.tools.title,
            actions: shell.tool_actions,
        },
        ..Default::default()
    }
}

/// Request adapters for the complete media dashboard handler.
pub struct MediaDashboardHandlerOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional consumer store used for recent rows and count queries.
    pub store: Option<Arc<dyn MediaAssetStore<E, R>>>,
    /// Optional guard returning an early dashboard denial reply.
    pub require_access: Option<MediaDashboardAccessGuard<E, R>>,
    /// Query parameter selecting the recent-media page.
    pub page_param: String,
    /// Recent-media items per page (must be strictly positive).
    pub page_size: i64,
    /// Configured library navigation destination.
    pub library_href: Option<crate::media::runtime::MediaRequestURLResolver>,
    /// Optional resolver for an asset edit destination.
    pub edit_href: Option<crate::media::management::MediaAssetDetailHref>,
    /// Optional resolver for an asset delete destination.
    pub delete_href: Option<crate::media::management::MediaAssetDetailHref>,
    /// Optional translation callback accepting ordered arguments.
    pub translate_text: Option<TranslateDashboardTextFunc>,
    /// Optional request-aware translation lookup for kind/status labels.
    pub translate_key: Option<crate::localization::TranslateKeyFunc<Request>>,
    /// Optional timestamp formatter for row metadata.
    pub format_date: Option<FormatDashboardDateFunc>,
    /// Optional observer of recoverable store failures.
    pub report_error: Option<DashboardErrorReporter<E>>,
    /// Optional effectful management shell builder.
    pub build_shell: Option<DashboardRequestBuilder<ContentDashboardShellVM, E, R>>,
    /// Optional effectful override of canonical dashboard search state.
    pub build_search: Option<DashboardRequestBuilder<DashboardSearchVM, E, R>>,
    /// Optional reply renderer; absence yields an explicit internal-error reply.
    pub render: Option<DashboardReplyRenderer<E, R>>,
}
/// Build a protected dashboard handler that composes shell, search, store content, and a native reply renderer.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] when `options.page_size <= 0`, or
/// [`crate::media::MediaError::InvalidStatus`] if HTTP 400/500 is rejected as a body status.
pub fn media_dashboard_handler<E: Send + 'static, R: Send + Sync + 'static>(
    options: MediaDashboardHandlerOptions<E, R>,
) -> Result<crate::routing::RouteHandler<E, R>, crate::media::MediaError> {
    if options.page_size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(options.page_size));
    }
    let internal_status = effect_server::BodyStatus::new(http::StatusCode::INTERNAL_SERVER_ERROR)
        .map_err(|_| {
        crate::media::MediaError::InvalidStatus(http::StatusCode::INTERNAL_SERVER_ERROR.as_u16())
    })?;
    let bad_request_status = effect_server::BodyStatus::new(http::StatusCode::BAD_REQUEST)
        .map_err(|_| {
            crate::media::MediaError::InvalidStatus(http::StatusCode::BAD_REQUEST.as_u16())
        })?;
    let options = Arc::new(options);
    Ok(Arc::new(move |request| {
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! {defect:effect::Defect::from(error),},
        };
        let options = options.clone();
        effect! {let request_capture=request.try_clone();let options=options.clone();
            let request=crate::media::assets::checked_media_capture(request_capture)?;
            let denied=match options.require_access.clone(){Some(require)=>require(&request)?,None=>None};
            match denied{Some(reply)=>reply,None=>match options.render.clone(){
                None=>effect_sync!{body:move ||{
                    effect_server::reply!{status(internal_status);
                        header(http::HeaderName::from_static("x-content-type-options"),http::HeaderValue::from_static("nosniff"));text("media dashboard renderer is not configured\n".to_owned());}
                }}?,
                Some(render)=>{
                    let captures=(||Ok::<_,effect::memory::MemoryError>((request.try_clone()?,request.try_clone()?,dashboard_record_href(&request,options.edit_href.as_ref())?,dashboard_record_href(&request,options.delete_href.as_ref())?)))();
                    let options=options.clone();let render=render.clone();
                    let (request,page_request,edit_href,delete_href)=crate::media::assets::checked_media_capture(captures)?;
                    let shell=match options.build_shell.clone(){Some(build)=>build(&request)?,None=>ContentDashboardShellVM::default()};
                    let library=options.library_href.as_ref().map_or_default(|resolve|resolve(&request).trim().to_owned());
                    let search=match options.build_search.clone(){Some(build)=>build(&request)?,None=>default_media_dashboard_search(&request,options.translate_text.as_ref())};
                    match build_media_dashboard_page(MediaDashboardPageOptions{request:Some(page_request),store:options.store.clone(),page_param:options.page_param.clone(),page_size:options.page_size,
                        library_href:library,edit_href,delete_href,search,translate_text:options.translate_text.clone(),translate_key:options.translate_key.clone(),format_date:options.format_date.clone(),report_error:options.report_error.clone()}){
                        Ok(page_program)=>{
                            let page=page_program?;
                            render(&request,build_media_content_dashboard_page(shell,page))?
                        }
                        Err(crate::media::MediaError::InvalidPage(_) | crate::media::MediaError::Overflow(_))=>effect_sync!{body:move ||{
                            effect_server::reply!{status(bad_request_status);
                                header(http::HeaderName::from_static("x-content-type-options"),http::HeaderValue::from_static("nosniff"));text("invalid media dashboard page\n".to_owned());}
                        }}?,
                        Err(error)=>effect::effect_die!{defect:effect::Defect::new(error.to_string()),}?,
                    }
                }
            }}
        }
    }))
}

/// Build the canonical search form using the current query, path, and localized labels.
fn default_media_dashboard_search(
    request: &Request,
    translate: Option<&TranslateDashboardTextFunc>,
) -> DashboardSearchVM {
    let t = |key: &str| translated(Some(request), translate, key, &[]);
    let placeholder = t("contentmgmt.media_dashboard.search_placeholder");
    new_dashboard_search_vm(DashboardSearchOptions {
        enabled: true,
        id: "media-dashboard-search".into(),
        form_id: "media-dashboard-search-form".into(),
        name: "search".into(),
        value: dashboard_search_query_value(Some(request)),
        aria_label: placeholder.clone(),
        placeholder,
        action: request.uri().path().trim().into(),
        shortcut_label: t("common.search_shortcut"),
    })
}
/// Retain a request for an asset destination callback and trim each resolved URL.
fn dashboard_record_href(
    request: &Request,
    callback: Option<&crate::media::management::MediaAssetDetailHref>,
) -> Result<Option<MediaDashboardRecordHref>, effect::memory::MemoryError> {
    let Some(callback) = callback else {
        return Ok(None);
    };
    let request = request.try_clone()?;
    let callback = Arc::clone(callback);
    Ok(Some(Arc::new(move |item: &MediaAssetRecord| {
        callback(&request, item).trim().to_owned()
    })))
}
