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

#pragma once

#include <memory>
#include <string>
#include <string_view>

#include <SDL3/SDL.h>

/* Measures and draws single lines of text in the font of the system's user
 * interface, or a monospaced one, em pixels high, because SDL only has its 8px debug font. GDI on
 * Windows, Core Text on macOS. */
class SdlTextCanvas
{
  public:
	SdlTextCanvas(int em, bool monospace);
	~SdlTextCanvas();
	SdlTextCanvas(const SdlTextCanvas&) = delete;
	SdlTextCanvas& operator=(const SdlTextCanvas&) = delete;

	[[nodiscard]] static std::wstring wide(const std::string& utf8);
	[[nodiscard]] SDL_Point size(std::wstring_view text) const;
	/* An empty canvas to draw to. */
	[[nodiscard]] bool create(int w, int h);
	/* With its top left corner at x, y, or its top right one. */
	void draw(int x, int y, std::wstring_view text, bool right = false);
	/* How much of the pixel is text. */
	[[nodiscard]] Uint8 ink(int x, int y) const;

  private:
	struct Impl;
	std::unique_ptr<Impl> _impl;
};
