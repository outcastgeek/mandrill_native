//! Consumer-store media shortcode resolution through the canonical content catalog.
use super::{EmbeddedMediaProps, embedded_media_block, view_text};
use crate::content::{
    ContentRenderOptions, RenderedContentFragment, ShortcodeCatalog, ShortcodeResolver,
    ShortcodeToken, shortcode_arg,
};
use crate::media::assets::{
    MediaAssetStore, MediaAssetURLResolver, media_asset_display_name, media_asset_primary_url,
    media_asset_thumbnail_url,
};
use effect::{Effect, effect};
use std::sync::Arc;

/// Consumer callback registering a supplied shortcode catalog without CMS-owned registry state.
type MediaCatalogRegistrar<'a, E, R> = dyn Fn(Arc<dyn ShortcodeCatalog<E, R>>) + Send + Sync + 'a;

/// Media shortcode resolver loading consumer assets and rendering canonical embedded markup.
pub struct MediaAssetShortcodeRenderer<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional consumer asset lookup capability.
    pub assets: Option<Arc<dyn MediaAssetStore<E, R>>>,
    /// Optional byte-preserving asset URL resolver.
    pub resolve: Option<MediaAssetURLResolver>,
    /// Kind treated as an image while resolving thumbnail previews.
    pub image_kind: String,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaAssetShortcodeRenderer<E, R> {
    /// Clone consumer store and URL resolver handles together with the image-kind setting.
    fn clone(&self) -> Self {
        Self {
            assets: self.assets.clone(),
            resolve: self.resolve.clone(),
            image_kind: self.image_kind.clone(),
        }
    }
}
#[must_use]
/// Retain the optional asset store and URL resolver with image as the preview kind.
pub fn new_media_asset_shortcode_renderer<E: Send + 'static, R: Send + Sync + 'static>(
    store: Option<Arc<dyn MediaAssetStore<E, R>>>,
    resolve: Option<MediaAssetURLResolver>,
) -> MediaAssetShortcodeRenderer<E, R> {
    MediaAssetShortcodeRenderer {
        assets: store,
        resolve,
        image_kind: "image".into(),
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> MediaAssetShortcodeRenderer<E, R> {
    /// Load the trimmed asset identity and produce a block fragment, returning an empty fragment when the store or asset is absent.
    pub fn render_media_shortcode(
        &self,
        id: crate::commands::InputBytes,
        _options: ContentRenderOptions,
    ) -> Effect<RenderedContentFragment, E, R> {
        let renderer = self.clone();
        effect! {let renderer=renderer.clone();let id=id.clone();
            match renderer.assets.clone(){
                None=>RenderedContentFragment::default(),
                Some(assets)=>{
                    let asset=assets.get_by_id(id.trim())?;
                    match asset{
                        None=>RenderedContentFragment::default(),
                        Some(asset)=>{
                            let image_kind=if renderer.image_kind.trim().is_empty(){"image"}else{renderer.image_kind.trim()};
                            let props=EmbeddedMediaProps{kind:asset.kind.trim().into(),url:view_text(media_asset_primary_url(&asset,renderer.resolve.as_ref())),thumbnail:view_text(media_asset_thumbnail_url(&asset,image_kind,renderer.resolve.as_ref())),
                                alt:view_text(asset.alt.trim()),title:view_text(media_asset_display_name(&asset)),description:view_text(asset.description.trim()),provider:view_text(asset.provider.trim()),caption:String::new()};
                            RenderedContentFragment{html:embedded_media_block(&props),block:true,cache_key:format!("media|{}",view_text(id.trim())),..Default::default()}
                        }
                    }
                }
            }
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ShortcodeResolver<E, R>
    for MediaAssetShortcodeRenderer<E, R>
{
    /// Declare the media shortcode name handled by this resolver.
    fn name(&self) -> String {
        "media".into()
    }
    /// Select the id or value shortcode argument and render it, returning an empty fragment for blank identity.
    fn resolve(
        &self,
        token: ShortcodeToken,
        options: ContentRenderOptions,
    ) -> Effect<RenderedContentFragment, E, R> {
        let id = shortcode_arg(&token, &["id", "value"]);
        if id.is_empty() {
            return effect::effect_sync! {body:RenderedContentFragment::default};
        }
        self.render_media_shortcode(id.into(), options)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ShortcodeCatalog<E, R>
    for MediaAssetShortcodeRenderer<E, R>
{
    /// Expose this media resolver as the sole entry of the supplied catalog.
    fn resolvers(&self) -> Vec<Arc<dyn ShortcodeResolver<E, R>>> {
        vec![Arc::new(self.clone())]
    }
}
/// Consumer-owned catalog registration; the CMS installs only the supplied resolver.
pub fn register_media_shortcode_catalog<E: Send + 'static, R: Send + Sync + 'static>(
    register: Option<&MediaCatalogRegistrar<'_, E, R>>,
    store: Option<Arc<dyn MediaAssetStore<E, R>>>,
    resolve: Option<MediaAssetURLResolver>,
) {
    if let Some(register) = register {
        register(Arc::new(new_media_asset_shortcode_renderer(store, resolve)));
    }
}
