# Atmos air quality, wildfire smoke and UV map

A public map for the Atmos Protect website: enter a ZIP code to see the nearest official air-quality reading,
active wildfires, satellite smoke and today's UV forecast. US only, from public-domain US government data:
EPA AirNow, EPA/National Weather Service UV Index, National Interagency Fire Center, NOAA Hazard Mapping System,
and US Census ZIP code areas.

A GitHub Actions workflow rebuilds the data every hour and publishes it with GitHub Pages. Nothing runs on anyone's laptop.

## What's here

| Path | What it is |
| --- | --- |
| `.github/workflows/refresh-map.yml` | Hourly job: builds the data and publishes the site |
| `scripts/build-map-data.ps1` | Downloads the government data and writes the site files |
| `template/map.html` | The map widget (HTML, CSS and JavaScript, no outside libraries) |
| `data/states.json` | US state outlines (US Census Bureau) for the base map |

## The published site

After a run, `https://<account>.github.io/atmos-map/` serves:

- `index.html`: the map on its own page, for checking it.
- `embed.html`: the block to paste into the Shopify store (a Custom Liquid section or a page's HTML). It already points at this site's data.
- `air_public.json`, `zip_index.json`, `states.json`: the data the map reads.

Optional settings on the `<div id="atmos-map">` line of `embed.html`:

- `data-air-url="/collections/air"` and `data-uv-url="/collections/uv"` show product buttons.
- `data-view="uv"` opens on the UV view, for the UV page.

## How often it updates

- **Air quality, fires and smoke:** every hour at :17. GitHub can start scheduled runs a few minutes late.
- **UV forecast:** EPA issues it once a day, so the 11:17–13:17 UTC runs fetch it and the other runs reuse it.
- **Keep-alive:** a weekly empty commit (Mondays) stops GitHub from pausing the schedule after 60 quiet days.
- **Manual run:** Actions tab → "Refresh map data" → "Run workflow".
