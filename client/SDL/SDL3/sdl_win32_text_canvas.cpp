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

#include <windows.h>

struct SdlTextCanvas::Impl
{
	HDC dc = nullptr;
	HFONT font = nullptr;
	HGDIOBJ oldFont = nullptr;
	HBITMAP bitmap = nullptr;
	HGDIOBJ oldBitmap = nullptr;
	void* bits = nullptr;
	int w = 0;
};

SdlTextCanvas::SdlTextCanvas(int em, bool monospace) : _impl(std::make_unique<Impl>())
{
	auto& i = *_impl;
	i.dc = CreateCompatibleDC(nullptr);
	if (!i.dc)
		return;
	/* Grayscale antialiasing: ClearType's colour fringes need an opaque
	 * background to look right. */
	i.font = CreateFontW(-em, 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE, DEFAULT_CHARSET,
	                     OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
	                     DEFAULT_PITCH, monospace ? L"Consolas" : L"Segoe UI");
	i.oldFont = SelectObject(i.dc, i.font);
}

SdlTextCanvas::~SdlTextCanvas()
{
	auto& i = *_impl;
	if (i.oldBitmap)
		(void)SelectObject(i.dc, i.oldBitmap);
	if (i.oldFont)
		(void)SelectObject(i.dc, i.oldFont);
	if (i.bitmap)
		(void)DeleteObject(i.bitmap);
	if (i.font)
		(void)DeleteObject(i.font);
	if (i.dc)
		(void)DeleteDC(i.dc);
}

std::wstring SdlTextCanvas::wide(const std::string& utf8)
{
	const auto size = static_cast<int>(utf8.size());
	const auto len = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), size, nullptr, 0);
	std::wstring w(static_cast<size_t>(len > 0 ? len : 0), L'\0');
	(void)MultiByteToWideChar(CP_UTF8, 0, utf8.data(), size, w.data(), len);
	return w;
}

SDL_Point SdlTextCanvas::size(std::wstring_view text) const
{
	SIZE size = {};
	(void)GetTextExtentPoint32W(_impl->dc, text.data(), static_cast<int>(text.size()), &size);
	return { static_cast<int>(size.cx), static_cast<int>(size.cy) };
}

bool SdlTextCanvas::create(int w, int h)
{
	auto& i = *_impl;
	BITMAPINFO info = {};
	info.bmiHeader.biSize = sizeof(info.bmiHeader);
	info.bmiHeader.biWidth = w;
	info.bmiHeader.biHeight = -h; /* top down */
	info.bmiHeader.biPlanes = 1;
	info.bmiHeader.biBitCount = 32;
	info.bmiHeader.biCompression = BI_RGB;
	i.bitmap = CreateDIBSection(i.dc, &info, DIB_RGB_COLORS, &i.bits, nullptr, 0);
	if (!i.bitmap || !i.bits)
		return false;
	i.w = w;
	i.oldBitmap = SelectObject(i.dc, i.bitmap);
	/* White on the black DIB: any channel is the text's coverage. */
	(void)SetTextColor(i.dc, RGB(0xff, 0xff, 0xff));
	(void)SetBkMode(i.dc, TRANSPARENT);
	return true;
}

void SdlTextCanvas::draw(int x, int y, std::wstring_view text, bool right)
{
	(void)SetTextAlign(_impl->dc, right ? TA_RIGHT : TA_LEFT);
	(void)TextOutW(_impl->dc, x, y, text.data(), static_cast<int>(text.size()));
	(void)GdiFlush();
}

Uint8 SdlTextCanvas::ink(int x, int y) const
{
	return static_cast<const Uint8*>(_impl->bits)[4ll * (1ll * _impl->w * y + x) + 1];
}
