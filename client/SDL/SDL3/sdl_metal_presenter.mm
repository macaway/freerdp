/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * SDL Client, the presenter on macOS
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/* SdlD3D11Presenter with Metal. The images of wulkan-host are IOSurfaces,
 * which are drawn from as they are. What only Windows has is missing: shared
 * memory sections, VAIL and the loss of the device. */

#include "sdl_d3d11_presenter.hpp"
#include "sdl_window.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <map>
#include <mutex>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <SDL3/SDL_metal.h>
#include <winpr/synch.h>
#include <winpr/handle.h>

namespace
{
	/* The shaders of sdl_d3d11_presenter.cpp. */
	const char shaderSource[] = R"(
#include <metal_stdlib>
using namespace metal;

struct VSOut { float4 pos [[position]]; float2 uv; };

/* One triangle covering the viewport. */
vertex VSOut vertexMain(uint id [[vertex_id]]) {
  VSOut o;
  o.uv = float2((id << 1) & 2, id & 2);
  o.pos = float4(o.uv * float2(2, -2) + float2(-1, 1), 0, 1);
  return o;
}

constexpr sampler smp(filter::linear, address::clamp_to_edge);

/* Alpha is forced: the X in BGRX is not guaranteed to be 0xff. */
fragment float4 frameMain(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
  return float4(tex.sample(smp, in.uv).rgb, 1);
}

/* A PQ frame on an SDR screen: AgX tone mapping with white at 203 nits. */
fragment float4 toneMapMain(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
  const float3x3 inset(float3(0.856627, 0.137319, 0.111898), float3(0.095121, 0.761242, 0.076799),
                       float3(0.048252, 0.101439, 0.811302));
  const float3x3 outset(float3(1.127101, -0.141330, -0.141330),
                        float3(-0.110607, 1.157824, -0.110607),
                        float3(-0.016494, -0.016494, 1.251936));
  const float3x3 bt2020to709(float3(1.6605, -0.1246, -0.0182), float3(-0.5876, 1.1329, -0.1006),
                             float3(-0.0728, -0.0083, 1.1187));
  float3 v = pow(tex.sample(smp, in.uv).rgb, 1 / 78.84375);
  v = pow(max(v - 0.8359375, 0) / (18.8515625 - 18.6875 * v), 1 / 0.1593017578125);
  v = inset * (v * 10000 / 203);
  v = saturate((log2(max(v, 1e-10)) + 12.47393) / (4.026069 + 12.47393));
  v = (((((15.5 * v - 40.14) * v + 31.96) * v - 6.868) * v + 0.4298) * v + 0.1191) * v - 0.00232;
  v = saturate(bt2020to709 * pow(max(outset * v, 0), 2.2));
  return float4(select(1.055 * pow(v, 1 / 2.4) - 0.055, v * 12.92, v <= 0.0031308), 1);
}

struct OverlayParams {
  float4 box;
  float4 color;
  float2 size;
  float alpha, boxAlpha, shadowAlpha, radius, blur, drop;
  float pqWhite;
};

/* The overlays are sRGB. In a PQ frame, their white is at pqWhite nits. */
float4 toPq(float4 c, float white) {
  if (white <= 0 || c.a <= 0)
    return c;
  const float3x3 bt709to2020(float3(0.6274, 0.0691, 0.0164), float3(0.3293, 0.9195, 0.0880),
                             float3(0.0433, 0.0114, 0.8956));
  float3 v = saturate(c.rgb / c.a);
  v = bt709to2020 * select(pow((v + 0.055) / 1.055, 2.4), v / 12.92, v <= 0.04045);
  float3 y = pow(max(v * white / 10000, 0), 0.1593017578125);
  v = pow((0.8359375 + 18.8515625 * y) / (1 + 18.6875 * y), 78.84375);
  return float4(v * c.a, c.a);
}

float boxDistance(constant OverlayParams& o, float2 p) {
  float2 q = abs(p - o.box.xy - o.box.zw / 2) - (o.box.zw / 2 - o.radius);
  return length(max(q, 0)) + min(max(q.x, q.y), 0.0) - o.radius;
}

/* The texture over a rounded box over its shadow, all premultiplied. */
fragment float4 overlayMain(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                            constant OverlayParams& o [[buffer(0)]]) {
  float2 p = in.uv * o.size;
  float b = saturate(0.5 - boxDistance(o, p)) * o.boxAlpha;
  float s = saturate(0.5 - boxDistance(o, p - float2(0, o.drop)) / o.blur);
  float shadow = o.shadowAlpha * s * s * (3 - 2 * s);
  float4 under = float4(o.color.rgb * b, b + shadow * (1 - b));
  float4 t = tex.sample(smp, in.uv);
  return toPq((t + (1 - t.a) * under) * o.alpha, o.pqWhite);
}
)";

	/* Frames handed to the window server that are not on the screen yet: the
	 * one it shows next, and the one after that. After a busy GPU, macOS may
	 * take a refresh longer for windows, for minutes: that takes a third. */
	constexpr LONG framesInFlight = 2;
	constexpr LONG framesInFlightSlow = 3;

	/* How long before a refresh a frame that waited for its slot is handed
	 * over. Enough for the copy. */
	constexpr double leadMs = 4.0;

	/* Outlives the presenter in the handlers of its last frames. */
	struct Sync
	{
		HANDLE slots = CreateSemaphoreA(nullptr, framesInFlight, framesInFlightSlow, nullptr);
		HANDLE drawn = CreateEventA(nullptr, FALSE, FALSE, nullptr);
		std::atomic<Uint64> completed = 0; /* draws the GPU is done with */

		std::mutex lock;
		/* Since the last compositionMode(). */
		double toScreen = 0.0; /* seconds from present() to the screen, summed up */
		unsigned shown = 0;
		unsigned notShown = 0;

		LONG count = framesInFlight;  /* of slots, free or not */
		LONG wanted = framesInFlight;
		double since = 0.0; /* when wanted changed */
		unsigned slow = 0;  /* frames in a row that took two refreshes */
		bool fast = true;   /* a frame took one refresh since then */
		double retry = 1.0; /* seconds until the next try without the third slot */

		void release()
		{
			std::scoped_lock guard(lock);
			if (count > wanted)
				count--;
			else
				(void)ReleaseSemaphore(slots, 1, nullptr);
		}

		/* Takes the third slot while frames need two refreshes. It tries without
		 * after 1 s, then less and less often: with it, frames can also be slow
		 * because they queue. A few slow frames after fast ones are only a
		 * hiccup. The lock is held. */
		void adapt(double start, double presented, double period)
		{
			if (wanted == framesInFlightSlow)
			{
				if (presented - since < retry)
					return;
				wanted = framesInFlight;
				since = presented;
				slow = 0;
				fast = false;
			}
			if (start < since)
				return;
			if (presented - start <= 1.9 * period)
			{
				slow = 0;
				fast = true;
				return;
			}
			if (++slow < (fast ? 30 : 4))
				return;
			retry = fast ? 1.0 : std::min(2.0 * retry, 16.0);
			wanted = framesInFlightSlow;
			since = presented;
			if (count < wanted)
			{
				count++;
				(void)ReleaseSemaphore(slots, 1, nullptr);
			}
		}

		Sync() = default;
		Sync(const Sync&) = delete;
		Sync& operator=(const Sync&) = delete;
		~Sync()
		{
			CloseHandle(slots);
			CloseHandle(drawn);
		}
	};

	MTLPixelFormat textureFormat(SDL_PixelFormat format)
	{
		switch (format)
		{
			case SDL_PIXELFORMAT_BGRA32:
			case SDL_PIXELFORMAT_BGRX32:
				return MTLPixelFormatBGRA8Unorm;
			case SDL_PIXELFORMAT_RGBA32:
			case SDL_PIXELFORMAT_RGBX32:
				return MTLPixelFormatRGBA8Unorm;
			default:
				return MTLPixelFormatInvalid;
		}
	}

	/* Asks wulkan-host for the IOSurface of the guest's resource id. */
	IOSurfaceRef openSurface(Uint32 id)
	{
		sockaddr_un addr = {};
		addr.sun_family = AF_UNIX;
		const auto path = getenv("WULKAN_SURFACES");
		(void)snprintf(addr.sun_path, sizeof(addr.sun_path), "%s",
		               path ? path : "wulkan-surfaces.sock");

		const auto fd = socket(AF_UNIX, SOCK_STREAM, 0);
		if (fd < 0)
			return nullptr;
		/* A host that hangs must not hang the window. */
		const timeval timeout = { 1, 0 };
		(void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
		uint32_t surface = 0;
		const bool ok = (connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) &&
		                (write(fd, &id, sizeof(id)) == sizeof(id)) &&
		                (recv(fd, &surface, sizeof(surface), MSG_WAITALL) == sizeof(surface));
		if (!ok)
			SDL_LogError(SDL_LOG_CATEGORY_RENDER, "metal presenter: no answer from %s: %s",
			             addr.sun_path, strerror(errno));
		close(fd);
		if (ok && (surface == 0))
			SDL_LogError(SDL_LOG_CATEGORY_RENDER, "metal presenter: wulkan-host has no image %u",
			             id);
		return (surface != 0) ? IOSurfaceLookup(surface) : nullptr;
	}
} // namespace

struct SdlD3D11Presenter::Impl
{
	SDL_MetalView view = nullptr;
	CAMetalLayer* layer = nil;
	id<MTLDevice> device = nil;
	id<MTLCommandQueue> queue = nil;
	id<MTLRenderPipelineState> framePipeline = nil;
	id<MTLRenderPipelineState> toneMapPipeline = nil;
	id<MTLRenderPipelineState> overlayPipeline = nil;
	std::shared_ptr<Sync> sync = std::make_shared<Sync>();

	/* Between draw() and present(). */
	id<CAMetalDrawable> drawable = nil;
	id<MTLCommandBuffer> commands = nil;
	Uint64 draws = 0;     /* handed to the GPU */
	Uint64 copyValue = 0; /* draws once the texture shown before is not read any more */

	/* The desktop: the texture of upload(), or one of shared. nil is black. */
	id<MTLTexture> frame = nil;
	id<MTLTexture> shown = nil;
	std::map<Uint64, id<MTLTexture>> shared;
	bool redraw = false;

	/* Of the frame shown next, see setColorTag() and setToneMap(). */
	bool pq = false;
	bool toneMap = false;
	float sdrWhite = 80.0f;
	double periodMs = 0.0;
	/* What the layer is set to. */
	bool layerPq = false;

	SDL_Point offset{ 0, 0 };
	SDL_FPoint scale{ 1.0f, 1.0f };

	/* As in the shader. */
	struct OverlayParams
	{
		std::array<float, 4> box = {};
		std::array<float, 4> color = {};
		std::array<float, 2> size = { 1.0f, 1.0f };
		float alpha = 1.0f;
		float boxAlpha = 0.0f;
		float shadowAlpha = 0.0f;
		float radius = 0.0f;
		float blur = 1.0f;
		float drop = 0.0f;
		float pqWhite = 0.0f;
		std::array<float, 3> pad = {};
	};
	static_assert(sizeof(OverlayParams) == 80);
	struct Overlay
	{
		id<MTLTexture> texture = nil;
		OverlayParams params;
	};
	Overlay overlay;
	Overlay notification;
	Overlay cursor;
	SDL_Point cursorHot{};
	SDL_Point cursorPos{};
	bool cursorVisible = false;
	bool notificationBottom = false;
	Uint64 notificationSince = 0;
	bool notificationFadingOut = false;
	bool animating = false;
	/* One opaque pixel in the damage colour. */
	id<MTLTexture> damageTexture = nil;
	std::vector<SDL_Rect> damage;

	~Impl()
	{
		if (view)
			SDL_Metal_DestroyView(view);
	}

	bool init(SDL_Window* window, bool vsync);
	id<MTLRenderPipelineState> pipeline(id<MTLLibrary> library, NSString* fragment, bool blend);
	id<MTLTexture> makeTexture(MTLPixelFormat format, int w, int h);
	bool setOverlay(Overlay& target, SDL_Surface* surface);
	void setLayerPq(bool enable);
	void drawOverlays(id<MTLRenderCommandEncoder> encoder, int w, int h);
};

id<MTLRenderPipelineState> SdlD3D11Presenter::Impl::pipeline(id<MTLLibrary> library,
                                                             NSString* fragment, bool blend)
{
	auto desc = [MTLRenderPipelineDescriptor new];
	desc.vertexFunction = [library newFunctionWithName:@"vertexMain"];
	desc.fragmentFunction = [library newFunctionWithName:fragment];
	auto color = desc.colorAttachments[0];
	color.pixelFormat = layer.pixelFormat;
	color.blendingEnabled = blend;
	color.sourceRGBBlendFactor = MTLBlendFactorOne;
	color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	color.sourceAlphaBlendFactor = MTLBlendFactorOne;
	color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;

	NSError* error = nil;
	auto state = [device newRenderPipelineStateWithDescriptor:desc error:&error];
	if (!state)
		SDL_LogError(SDL_LOG_CATEGORY_RENDER, "metal presenter: %s",
		             error.localizedDescription.UTF8String);
	return state;
}

bool SdlD3D11Presenter::Impl::init(SDL_Window* window, bool vsync)
{
	view = SDL_Metal_CreateView(window);
	if (!view)
	{
		SDL_LogError(SDL_LOG_CATEGORY_RENDER, "metal presenter: %s", SDL_GetError());
		return false;
	}
	layer = (__bridge CAMetalLayer*)SDL_Metal_GetLayer(view);
	device = MTLCreateSystemDefaultDevice();
	queue = [device newCommandQueue];
	if (!layer || !queue || !sync->slots || !sync->drawn)
		return false;

	layer.device = device;
	/* 10 bits, for the precision of 10-bit and HDR frames. */
	layer.pixelFormat = MTLPixelFormatBGR10A2Unorm;
	layer.framebufferOnly = YES;
	layer.opaque = YES;
	layer.displaySyncEnabled = vsync;
	layer.maximumDrawableCount = framesInFlightSlow;
	setLayerPq(false);

	NSError* error = nil;
	auto library = [device newLibraryWithSource:@(shaderSource) options:nil error:&error];
	if (!library)
	{
		SDL_LogError(SDL_LOG_CATEGORY_RENDER, "metal presenter: %s",
		             error.localizedDescription.UTF8String);
		return false;
	}
	framePipeline = pipeline(library, @"frameMain", false);
	toneMapPipeline = pipeline(library, @"toneMapMain", false);
	overlayPipeline = pipeline(library, @"overlayMain", true);

	damageTexture = makeTexture(MTLPixelFormatBGRA8Unorm, 1, 1);
	const Uint32 magenta = 0xffff00ff;
	[damageTexture replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
	                 mipmapLevel:0
	                   withBytes:&magenta
	                 bytesPerRow:4];
	return framePipeline && toneMapPipeline && overlayPipeline && damageTexture;
}

void SdlD3D11Presenter::Impl::setLayerPq(bool enable)
{
	layerPq = enable;
	auto space =
	    CGColorSpaceCreateWithName(enable ? kCGColorSpaceITUR_2100_PQ : kCGColorSpaceSRGB);
	layer.colorspace = space;
	CGColorSpaceRelease(space);
	layer.wantsExtendedDynamicRangeContent = enable;
	/* The guest's SDR white gets as bright as the Mac's. macOS maps what is
	 * brighter than the screen can show. */
	layer.EDRMetadata = enable ? [CAEDRMetadata HDR10MetadataWithMinLuminance:0.0f
	                                                             maxLuminance:10000.0f
	                                                       opticalOutputScale:sdrWhite]
	                           : nil;
}

id<MTLTexture> SdlD3D11Presenter::Impl::makeTexture(MTLPixelFormat format, int w, int h)
{
	auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
	                                                               width:static_cast<NSUInteger>(w)
	                                                              height:static_cast<NSUInteger>(h)
	                                                           mipmapped:NO];
	desc.storageMode = MTLStorageModeShared;
	desc.usage = MTLTextureUsageShaderRead;
	return [device newTextureWithDescriptor:desc];
}

SdlD3D11Presenter::SdlD3D11Presenter(std::unique_ptr<Impl> impl) : _impl(std::move(impl))
{
}

SdlD3D11Presenter::~SdlD3D11Presenter() = default;

std::unique_ptr<SdlD3D11Presenter> SdlD3D11Presenter::create(void* hwnd, bool vsync,
                                                             [[maybe_unused]] bool zeroCopy)
{
	@autoreleasepool
	{
		auto impl = std::make_unique<Impl>();
		if (!impl->init(static_cast<SDL_Window*>(hwnd), vsync))
			return nullptr;
		return std::unique_ptr<SdlD3D11Presenter>(new SdlD3D11Presenter(std::move(impl)));
	}
}

void SdlD3D11Presenter::setMapping(SDL_Point offset, SDL_FPoint scale)
{
	_impl->offset = offset;
	_impl->scale = scale;
}

/* shortcut: writes into a texture that the last draw may still read, which can
 * tear. Only what comes before the first frame of wulkan-host goes this way. */
bool SdlD3D11Presenter::upload(SDL_Surface* surface, const std::vector<SDL_Rect>& rects,
                               UploadInfo* info)
{
	if (!surface)
		return false;
	const auto format = textureFormat(surface->format);
	if (format == MTLPixelFormatInvalid)
	{
		SDL_LogError(SDL_LOG_CATEGORY_RENDER, "metal presenter: unsupported pixel format %s",
		             SDL_GetPixelFormatName(surface->format));
		return false;
	}

	auto& frame = _impl->frame;
	const SDL_Rect full{ 0, 0, surface->w, surface->h };
	auto copy = rects;
	if (!frame || (frame.pixelFormat != format) ||
	    (frame.width != static_cast<NSUInteger>(surface->w)) ||
	    (frame.height != static_cast<NSUInteger>(surface->h)))
	{
		frame = _impl->makeTexture(format, surface->w, surface->h);
		if (!frame)
			return false;
		copy.clear();
	}
	if (copy.empty())
		copy.push_back(full);

	for (const auto& rect : copy)
	{
		SDL_Rect r{};
		if (!SDL_GetRectIntersection(&rect, &full, &r))
			continue;
		const auto pixels =
		    static_cast<const Uint8*>(surface->pixels) + 1ll * surface->pitch * r.y + 4ll * r.x;
		[frame replaceRegion:MTLRegionMake2D(static_cast<NSUInteger>(r.x),
		                                     static_cast<NSUInteger>(r.y),
		                                     static_cast<NSUInteger>(r.w),
		                                     static_cast<NSUInteger>(r.h))
		         mipmapLevel:0
		           withBytes:pixels
		         bytesPerRow:static_cast<NSUInteger>(surface->pitch)];
		if (info)
			info->bytes += 4ull * static_cast<Uint64>(r.w) * static_cast<Uint64>(r.h);
	}
	_impl->shown = frame;
	if (info)
		info->path = UploadPath::cpu;
	return true;
}

void* SdlD3D11Presenter::createShared(Uint64, int, int, Uint32, Uint32, Sint32)
{
	return nullptr;
}

bool SdlD3D11Presenter::uploadShared(Uint64 sharedId, const std::vector<SDL_Rect>& rects,
                                     UploadInfo* info)
{
	if (!SdlWindow::isHostTexture(sharedId))
		return false;

	id<MTLTexture> texture = nil;
	/* Without an image the guest's screen is black. */
	if (const auto image = static_cast<Uint32>(sharedId); image != 0)
	{
		auto it = _impl->shared.find(sharedId);
		if (it == _impl->shared.end())
		{
			auto surface = openSurface(image);
			if (!surface)
				return false;
			auto desc = [MTLTextureDescriptor
			    texture2DDescriptorWithPixelFormat:(IOSurfaceGetPixelFormat(surface) == 'l10r')
			                                           ? MTLPixelFormatRGB10A2Unorm /* as the
			                                                                           host */
			                                           : MTLPixelFormatBGRA8Unorm
			                                 width:IOSurfaceGetWidth(surface)
			                                height:IOSurfaceGetHeight(surface)
			                             mipmapped:NO];
			desc.usage = MTLTextureUsageShaderRead;
			texture = [_impl->device newTextureWithDescriptor:desc iosurface:surface plane:0];
			CFRelease(surface);
			if (!texture)
				return false;
			it = _impl->shared.emplace(sharedId, texture).first;
		}
		texture = it->second;
	}

	/* The other texture is read until the draws so far are done. */
	_impl->shown = texture;
	_impl->copyValue = _impl->draws;

	if (info)
	{
		info->path = UploadPath::host;
		if (rects.empty())
			info->bytes = 4ull * texture.width * texture.height;
		for (const auto& r : rects)
			info->bytes += 4ull * static_cast<Uint64>(r.w) * static_cast<Uint64>(r.h);
	}
	return true;
}

/* The command buffers keep what they read. */
void SdlD3D11Presenter::dropShared(Uint64 id)
{
	_impl->shared.erase(id);
}

void* SdlD3D11Presenter::waitHandle() const
{
	return _impl->sync->slots;
}

bool SdlD3D11Presenter::copyPending() const
{
	return _impl->sync->completed < _impl->copyValue;
}

void* SdlD3D11Presenter::copyHandle() const
{
	return _impl->sync->drawn;
}

bool SdlD3D11Presenter::setOverlay(SDL_Surface* surface)
{
	return _impl->setOverlay(_impl->overlay, surface);
}

bool SdlD3D11Presenter::setNotification(SDL_Surface* surface, bool bottom)
{
	/* Hiding fades the one shown out; draw() drops it after. */
	if (!surface)
	{
		if (_impl->notification.texture && !_impl->notificationFadingOut)
		{
			_impl->notificationFadingOut = true;
			_impl->notificationSince = SDL_GetTicksNS();
		}
		return true;
	}
	_impl->notificationBottom = bottom;
	_impl->notificationFadingOut = false;
	_impl->notificationSince = SDL_GetTicksNS();
	return _impl->setOverlay(_impl->notification, surface);
}

bool SdlD3D11Presenter::setCursor(SDL_Surface* surface, SDL_Point hotspot)
{
	_impl->cursorHot = hotspot;
	return _impl->setOverlay(_impl->cursor, surface);
}

void SdlD3D11Presenter::setCursorPosition(SDL_Point pos, bool visible)
{
	_impl->cursorPos = pos;
	_impl->cursorVisible = visible;
}

bool SdlD3D11Presenter::animating() const
{
	return _impl->animating;
}

bool SdlD3D11Presenter::Impl::setOverlay(Overlay& target, SDL_Surface* surface)
{
	target = {};
	if (!surface)
		return true;

	target.texture = makeTexture(MTLPixelFormatBGRA8Unorm, surface->w, surface->h);
	if (!target.texture)
		return false;
	[target.texture replaceRegion:MTLRegionMake2D(0, 0, static_cast<NSUInteger>(surface->w),
	                                              static_cast<NSUInteger>(surface->h))
	                  mipmapLevel:0
	                    withBytes:surface->pixels
	                  bytesPerRow:static_cast<NSUInteger>(surface->pitch)];

	auto& p = target.params;
	p.size = { static_cast<float>(surface->w), static_cast<float>(surface->h) };
	const auto props = SDL_GetSurfaceProperties(surface);
	if (!SDL_HasProperty(props, SDL_D3D11_OVERLAY_BOX_W))
		return true;
	const auto get = [props](const char* name) { return SDL_GetFloatProperty(props, name, 0.0f); };
	p.box = { get(SDL_D3D11_OVERLAY_BOX_X), get(SDL_D3D11_OVERLAY_BOX_Y),
		      get(SDL_D3D11_OVERLAY_BOX_W), get(SDL_D3D11_OVERLAY_BOX_H) };
	p.radius = get(SDL_D3D11_OVERLAY_BOX_RADIUS);
	p.boxAlpha = get(SDL_D3D11_OVERLAY_BOX_ALPHA);
	const auto rgb = SDL_GetNumberProperty(props, SDL_D3D11_OVERLAY_BOX_COLOR, 0);
	for (size_t c = 0; c < 3; c++)
		p.color[c] = static_cast<float>((rgb >> (16 - 8 * c)) & 0xff) / 255.0f;
	p.shadowAlpha = get(SDL_D3D11_OVERLAY_SHADOW_ALPHA);
	p.blur = std::max(get(SDL_D3D11_OVERLAY_SHADOW_BLUR), 1.0f);
	p.drop = get(SDL_D3D11_OVERLAY_SHADOW_DROP);
	return true;
}

void SdlD3D11Presenter::setDamage(const std::vector<SDL_Rect>& rects)
{
	_impl->damage = rects;
}

bool SdlD3D11Presenter::takeRedrawRequest()
{
	const auto redraw = _impl->redraw;
	_impl->redraw = false;
	return redraw;
}

/* EOTF 2 is PQ. */
void SdlD3D11Presenter::setColorTag(Uint32, Uint32 eotf)
{
	_impl->pq = (eotf == 2);
}

void SdlD3D11Presenter::setSdrWhite(float nits)
{
	_impl->sdrWhite = nits;
}

void SdlD3D11Presenter::setToneMap(bool enable)
{
	_impl->toneMap = enable;
}

void SdlD3D11Presenter::setRefreshPeriod(double ms)
{
	_impl->periodMs = ms;
}

const char* SdlD3D11Presenter::colorSpaceName() const
{
	if (_impl->layerPq)
		return "PQ";
	return _impl->pq ? "PQ tone mapped to sRGB" : "sRGB";
}

std::string SdlD3D11Presenter::compositionMode()
{
	auto& sync = *_impl->sync;
	std::scoped_lock lock(sync.lock);
	std::array<char, 80> text = {};
	if (sync.shown > 0)
		(void)snprintf(text.data(), text.size(), "on screen after %.1f ms",
		               1000.0 * sync.toScreen / sync.shown);
	std::string mode = text.data();
	if (sync.notShown > 0)
		mode += ", " + std::to_string(sync.notShown) + " not shown";
	sync.toScreen = 0.0;
	sync.shown = 0;
	sync.notShown = 0;
	return mode;
}

void SdlD3D11Presenter::Impl::drawOverlays(id<MTLRenderCommandEncoder> encoder, int w, int h)
{
	[encoder setRenderPipelineState:overlayPipeline];
	const auto draw = [this, encoder](id<MTLTexture> texture, OverlayParams params, float x, float y,
	                            float width, float height, float alpha)
	{
		params.alpha = alpha;
		params.pqWhite = layerPq ? sdrWhite : 0.0f;
		[encoder setViewport:MTLViewport{ x, y, width, height, 0.0, 1.0 }];
		[encoder setFragmentTexture:texture atIndex:0];
		[encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
		[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
	};
	const auto drawOverlay = [&draw](const Overlay& o, float x, float y, float alpha,
	                                 SDL_FPoint s = { 1.0f, 1.0f })
	{
		if (o.texture)
			draw(o.texture, o.params, x, y, o.params.size[0] * s.x, o.params.size[1] * s.y, alpha);
	};

	/* Two pixels wide, inside the rect. */
	for (const auto& r : damage)
	{
		const int t = std::min({ 2, r.w, r.h });
		if (t <= 0)
			continue;
		for (const auto& e :
		     { SDL_Rect{ r.x, r.y, r.w, t }, SDL_Rect{ r.x, r.y + r.h - t, r.w, t },
		       SDL_Rect{ r.x, r.y, t, r.h }, SDL_Rect{ r.x + r.w - t, r.y, t, r.h } })
			draw(damageTexture, {}, static_cast<float>(e.x), static_cast<float>(e.y),
			     static_cast<float>(e.w), static_cast<float>(e.h), 1.0f);
	}
	drawOverlay(overlay, 0.0f, 0.0f, 1.0f);

	/* Fades in over 200 ms and out over 150 ms, quick at first, and slides in
	 * from its edge by a sixth of its height. */
	const auto fadeMs = notificationFadingOut ? 150.0f : 200.0f;
	const auto elapsedMs = static_cast<float>(SDL_GetTicksNS() - notificationSince) / 1000000.0f;
	const auto progress = std::clamp(elapsedMs / fadeMs, 0.0f, 1.0f);
	const auto eased = 1.0f - ((1.0f - progress) * (1.0f - progress) * (1.0f - progress));
	const auto visible = notificationFadingOut ? 1.0f - eased : eased;
	animating = notification.texture && (progress < 1.0f);
	if (notificationFadingOut && (progress >= 1.0f))
		notification = {};
	const auto& size = notification.params.size;
	const auto slide = std::round((1.0f - visible) * size[1] / 6.0f);
	drawOverlay(notification,
	            std::floor(std::max(0.0f, (static_cast<float>(w) - size[0]) / 2.0f)),
	            notificationBottom ? std::max(0.0f, static_cast<float>(h) - size[1]) + slide
	                               : -slide,
	            visible);

	/* On top of everything, like a hardware cursor. */
	if (cursorVisible)
		drawOverlay(cursor,
		            static_cast<float>(offset.x) +
		                static_cast<float>(cursorPos.x - cursorHot.x) * scale.x,
		            static_cast<float>(offset.y) +
		                static_cast<float>(cursorPos.y - cursorHot.y) * scale.y,
		            1.0f, scale);
}

bool SdlD3D11Presenter::draw()
{
	@autoreleasepool
	{
		if (const auto pq = _impl->pq && !_impl->toneMap; pq != _impl->layerPq)
			_impl->setLayerPq(pq);
		_impl->drawable = [_impl->layer nextDrawable];
		if (!_impl->drawable)
		{
			/* The slot was not used. */
			_impl->sync->release();
			_impl->redraw = true;
			return false;
		}
		auto target = _impl->drawable.texture;

		auto pass = [MTLRenderPassDescriptor new];
		pass.colorAttachments[0].texture = target;
		pass.colorAttachments[0].loadAction = MTLLoadActionClear;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

		_impl->commands = [_impl->queue commandBuffer];
		auto encoder = [_impl->commands renderCommandEncoderWithDescriptor:pass];
		if (auto frame = _impl->shown)
		{
			[encoder setViewport:MTLViewport{ static_cast<double>(_impl->offset.x),
			                                  static_cast<double>(_impl->offset.y),
			                                  static_cast<double>(frame.width) * _impl->scale.x,
			                                  static_cast<double>(frame.height) * _impl->scale.y,
			                                  0.0, 1.0 }];
			[encoder setRenderPipelineState:(_impl->pq && _impl->toneMap) ? _impl->toneMapPipeline
			                                                              : _impl->framePipeline];
			[encoder setFragmentTexture:frame atIndex:0];
			[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		}
		_impl->drawOverlays(encoder, static_cast<int>(target.width),
		                    static_cast<int>(target.height));
		[encoder endEncoding];
		return true;
	}
}

bool SdlD3D11Presenter::present()
{
	@autoreleasepool
	{
		auto sync = _impl->sync;
		/* The slot is free shortly before the first refresh after the frame got
		 * on the screen. If it were free at once, a frame that waited for it
		 * would queue behind the one for that refresh, and so would all after
		 * it: each a refresh late. Now a newer frame can still replace it. The
		 * frames of a hidden window or a sleeping screen never get on the
		 * screen: a timer frees theirs. */
		auto freed = std::make_shared<std::atomic<bool>>(false);
		const auto release = [sync, freed]
		{
			if (!freed->exchange(true))
				sync->release();
		};

		const auto start = CACurrentMediaTime();
		const auto period = _impl->periodMs / 1000.0;
		[_impl->drawable addPresentedHandler:^(id<MTLDrawable> shown) {
		  {
			  std::scoped_lock lock(sync->lock);
			  if (shown.presentedTime <= 0.0)
			  {
				  sync->notShown++;
				  return;
			  }
			  sync->toScreen += shown.presentedTime - start;
			  sync->shown++;
			  if (period > 0.0)
				  sync->adapt(start, shown.presentedTime, period);
		  }
		  const auto left = shown.presentedTime + period - leadMs / 1000.0 - CACurrentMediaTime();
		  if (left <= 0.0)
		  {
			  release();
			  return;
		  }
		  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(left * NSEC_PER_SEC)),
		                 dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
			                 release();
		                 });
		}];
		const auto number = ++_impl->draws;
		[_impl->commands addCompletedHandler:^(id<MTLCommandBuffer>) {
		  sync->completed = number;
		  (void)SetEvent(sync->drawn);
		  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
		                 dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
			                 release();
		                 });
		}];
		[_impl->commands presentDrawable:_impl->drawable];
		[_impl->commands commit];
		_impl->commands = nil;
		_impl->drawable = nil;
		return true;
	}
}
