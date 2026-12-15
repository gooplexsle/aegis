# ChatGPT avatar source

`ChatGPT-Blossom.svg` is the unmodified black OpenAI Blossom mark from the official [OpenAI brand assets](https://openai.com/brand/).

- Download: <https://cdn.openai.com/brand/openai-logos.zip>
- Archive member: `OpenAI-logos/SVGs/OAI_OpenAI-Blossom_Black.svg`
- The OpenAI Blossom mark belongs to OpenAI.

`Sources/PetUI/Render/ChatGPTAvatar.swift` retains the official path coordinates. It draws the first closed subpath as a black silhouette and fills the seven interior cutouts in white. This keeps the knot readable on dark windows and prevents white from bleeding into the antialiased outer edge. Everything outside the knot is transparent, with no tile, border, or shadow.

A uniform 0.94 transform preserves the mark's proportions and converts SVG's y direction. The SVG is kept here for provenance and is not loaded at runtime. Both the normal avatar and its edge handle use the same 44 pt artwork and silhouette hit area.
