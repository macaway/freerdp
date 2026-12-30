/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * SDL Client, text for the presenter's overlays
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

#include "sdl_text_canvas.hpp"

#include <cmath>
#include <vector>

#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>

struct SdlTextCanvas::Impl
{
	CTFontRef font = nullptr;
	CGContextRef context = nullptr;
	std::vector<Uint8> pixels;
	int w = 0;
	int h = 0;

	[[nodiscard]] CTLineRef line(std::wstring_view text) const CF_RETURNS_RETAINED
	{
		auto string = [[NSString alloc] initWithBytes:text.data()
		                                       length:text.size() * sizeof(wchar_t)
		                                     encoding:NSUTF32LittleEndianStringEncoding];
		auto attributes = @{
			(id)kCTFontAttributeName : (__bridge id)font,
			(id)kCTForegroundColorFromContextAttributeName : @YES
		};
		auto attributed = [[NSAttributedString alloc] initWithString:string ? string : @""
		                                                  attributes:attributes];
		return CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);
	}
};

SdlTextCanvas::SdlTextCanvas(int em, bool monospace) : _impl(std::make_unique<Impl>())
{
	_impl->font = CTFontCreateUIFontForLanguage(
	    monospace ? kCTFontUIFontUserFixedPitch : kCTFontUIFontSystem, em, nullptr);
}

SdlTextCanvas::~SdlTextCanvas()
{
	if (_impl->context)
		CGContextRelease(_impl->context);
	if (_impl->font)
		CFRelease(_impl->font);
}

std::wstring SdlTextCanvas::wide(const std::string& utf8)
{
	@autoreleasepool
	{
		auto data = [@(utf8.c_str()) dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
		return { static_cast<const wchar_t*>(data.bytes), data.length / sizeof(wchar_t) };
	}
}

SDL_Point SdlTextCanvas::size(std::wstring_view text) const
{
	@autoreleasepool
	{
		auto line = _impl->line(text);
		CGFloat ascent = 0.0;
		CGFloat descent = 0.0;
		CGFloat leading = 0.0;
		const auto width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
		CFRelease(line);
		return { static_cast<int>(std::ceil(width)),
			     static_cast<int>(std::ceil(CTFontGetAscent(_impl->font)) +
			                      std::ceil(CTFontGetDescent(_impl->font))) };
	}
}

bool SdlTextCanvas::create(int w, int h)
{
	auto& i = *_impl;
	i.w = w;
	i.h = h;
	i.pixels.assign(static_cast<size_t>(w) * static_cast<size_t>(h), 0);
	i.context = CGBitmapContextCreate(i.pixels.data(), static_cast<size_t>(w),
	                                  static_cast<size_t>(h), 8, static_cast<size_t>(w), nullptr,
	                                  static_cast<CGBitmapInfo>(kCGImageAlphaOnly));
	return i.context != nullptr;
}

void SdlTextCanvas::draw(int x, int y, std::wstring_view text, bool right)
{
	@autoreleasepool
	{
		auto line = _impl->line(text);
		if (right)
			x -= size(text).x;
		/* Core Graphics counts from the bottom, to the baseline. */
		CGContextSetTextPosition(_impl->context, x,
		                         _impl->h - y - std::ceil(CTFontGetAscent(_impl->font)));
		CTLineDraw(line, _impl->context);
		CFRelease(line);
	}
}

Uint8 SdlTextCanvas::ink(int x, int y) const
{
	return _impl->pixels[static_cast<size_t>(_impl->w) * static_cast<size_t>(y) +
	                     static_cast<size_t>(x)];
}
