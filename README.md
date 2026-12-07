# ARCapture (iOS)

A barebones iPhone capture app for compositing CG into real footage. It has three workflow tabs plus Files:

1. **Scan.** A guided LiDAR room scan. The live mesh is drawn over the camera; chips tick off floor, walls and ceiling; one hint line says what to do next.
   - Saves a world-space mesh, posed keyframes (RGB + LiDAR depth) and an ARKit world map, so later sessions can align to the scan.
2. **Light.** HDR light probes, as many as you want per folder.
   - Hold the phone near the CG's height and tap **Start probe here**. ARKit measures the height above the floor (a straight-down raycast), so there's no preset. Repeat at several positions in the room for spatially varying lighting; align each probe to the same scan.
   - Aim the ring at each dot (16 directions: 12 around the horizon and 4 upward). This is a faster first-pass sweep than the previous 29 directions, with less lower-hemisphere coverage. At each dot it holds exposure, ISO and white balance fixed and shoots the brackets automatically (0/−3/−6 EV, optionally −9), then turns the dot green.
   - Every image is saved with its pose and the exposure ARKit actually reported.
3. **Record.** Takes as 4K HEVC (unstabilised) with, for every frame:
   - camera pose and intrinsics;
   - LiDAR depth plus confidence;
   - a person mask, when the device supports it;
   - audio, as a separate file.
   - Exposure and white balance are locked by default. Tap **Align** to relocalize against the folder's scan, so takes, probes and the mesh share one coordinate frame.
   - **Zoom:** tap 1×, 1.5×, 2× or 3×, or pinch. The viewfinder shows the 9:16 delivery frame at that zoom; the zoom is locked while a take records.
     - It's digital. ARKit only tracks on the main 1× camera, so `video.mov` always keeps the full frame and `meta.json` records the zoom; the pipeline makes the same crop in post, with the camera track intact.
     - 4K held upright is 2160×3840, so up to 2× still gives full 1080×1920. Above that the chip says **Softer than 1080p**.
   - **Live character preview:** tap **Place character**, then tap a visible ground surface in the viewfinder. A temporary mannequin stays anchored in the AR scene; tap **Move character** to reposition it or **Remove** to clear it. Record mode enables ARKit light estimation and LiDAR mesh occlusion where supported.
     - **Probes:** when a Light probe finishes, the app merges its exposure brackets and camera views into `probe.hdr` (512×256, linear) plus a tone-mapped `probe_preview.png`, and writes the light sources and floor material it found to `scene_lighting.json`. The Mac `tools/probe_hdri.py` script remains available for comparison or older captures.
     - **Probe lighting** (the light button) lights the character from the probe *nearest to it*. The character, its shadows and its floor reflection are drawn by the app's own Metal pass (`ProbeRenderer`), on top of the camera frame, in the probe's own units. RealityKit only supplies the camera image and the depth of real-world occluders.
       1. **Found lights.** The brightest regions of the probe panorama (more than 6× the room's median radiance) become explicit lights. Each is raycast from the probe centre into the scan mesh: a window hit, or no hit, is a distant light; any other hit is a local light at that surface. Each is treated as a disc of its measured size, so its shadows have real penumbras.
       2. **Fill.** Everything else in the panorama is projected onto spherical harmonics and lights the character as soft fill. How much of it the character blocks is ray traced (step 3).
       3. **Ray-traced occlusion.** Whenever the character, its position or the lighting changes, a Metal ray-tracing pass (triangle acceleration structure over the character, about 0.1 s on an iPhone 15) bakes two things: for every character vertex and every floor texel around it, how much of the fill the body blocks (stored as spherical harmonics, so it stays correct for any fill) and what fraction of each found light's disc is visible. Rendering then only looks the result up, so it costs nothing per frame. That gives self-shadowing, ambient occlusion in creases and soft contact shadows on the floor. Until a bake finishes, shadow maps and sphere proxies stand in.
       4. **Reflections** on the character come from the full panorama, blurred by roughness.
       5. **Real surfaces are never re-rendered.** The floor is multiplied by (light with the character) / (light without it), so its own colour cancels out. The floor reflection is the character mirrored in the floor plane, weighted by Fresnel × the floor's glossiness.
       6. **Camera match.** Exposure and white balance are locked (white balance at the probe's). The character's brightness is set from the floor: the camera's current view of the floor divided by the probe's floor radiance (the exposure metadata ratio is only the fallback, and read about 1.5× too bright on test). The character is drawn with 4× MSAA, then gets the camera's black level, a saturation match and matching grain, and is encoded the way the probe images were decoded.
       7. **Real things in front hide it.** Every frame, ARKit's LiDAR depth image is compared with the character's depth, so a person, a hand or furniture in front of the character covers it. The depth image is only 256 pixels wide, so each screen pixel takes a weighted vote of the 9 depth pixels around it, weighted by how similar the camera colour is (joint bilateral upsampling); that makes the cut follow the real object's outline rather than the depth grid. The floor never hides the character, and things standing on the floor take the shadow of the floor under them and cover the reflection. The LiDAR mesh still hides it too where a scan exists. **Real objects hide it** in Tune turns this off.
       - Tune: **Overall** (brightness trim), **Shadow**, **Contact**, **Reflect**, **Floor rough**, **Grain**, **Colour**, **Size**; views **Clay** (lighting only), **Shadow** (the ratio applied to the floor) and **Depth** (the LiDAR depth over the camera, for checking that it lines up).
     - **Fox (animated):** picking **Fox** in the character picker switches to a second, separate path. The Fox is a RealityKit entity loaded from `CharacterAssets`, with fully metallic, polished materials and its idle animation playing. Its light button reads **Blend nearby probes**: probes aligned to the same scan/session are loaded from HDR using the app's RGBE decoder (with PNG fallback) and the nearest two environments are blended by the Fox's position, as RealityKit image-based light (iOS 18+). Missing outputs are rebuilt from saved frames when possible. While the Fox is selected, Record turns on ARKit environment texturing for live reflections. On iOS 18+, RealityKit's grounding-shadow component is applied to each Fox mesh; earlier iOS versions keep the soft contact-shadow decal. This grounding effect assumes overhead light and does not follow a measured window or lamp direction. The probe renderer's found lights, ray-traced shadows, floor reflection and camera match do not apply to the Fox, and switching between the Fox and the other characters turns probe lighting off until you tap the light button again.
     - **Characters:** Tunto (the CS184 creature, baked to `Sources/Tunto.chr` by `tools/export_character.py`), a chrome + matte ball pair for checking the light, the sphere bear, or a `character.usdz` in the active folder (drawn in its rest pose; skeletal animation isn't carried over).
     - **Floor material** comes from the probe itself. Albedo = π × floor radiance / irradiance from above. Roughness comes from how bright the floor is where it mirrors the key light. Both are written to `scene_lighting.json`.
     - **Labels** pins room labels (table, seat, window, door from ARKit's mesh classes, plus found lamps) in the viewfinder.
     - `video.mov` remains the full-resolution camera plate; ReplayKit also records `composite.mov` with the on-screen view (character included) and visible app controls.

The Fox model is from the [Khronos glTF Sample Assets](https://github.com/KhronosGroup/glTF-Sample-Assets/tree/main/Models/Fox). The model is CC0; the rig/animations and glTF conversion are CC-BY 4.0.

**Files** (fourth tab, or tap the folder pill top-left) keep everything for one location or video together. Folders can nest (e.g. `kitchen/day2`); open one and tap **Capture here** to send new scans, probes and takes into it. Swipe or long-press to rename, delete (folders ask first) or share/AirDrop.

## Build (Mac mini)

```bash
brew install xcodegen            # already installed at /opt/homebrew/bin
git clone https://github.com/RonnieyL/ARCapture-iOS.git && cd ARCapture-iOS/ARCapture
DEVELOPMENT_TEAM=<your team id> xcodegen   # or run plain `xcodegen` and pick the team in Xcode
open ARCapture.xcodeproj
```

- In Xcode, open **Signing & Capabilities** and pick your team if it isn't set.
- Plug in the iPhone (Developer Mode on) and press **Run**.
- **Requirements:** iOS 17+ and a LiDAR iPhone (12 Pro or later Pro). Tested target: iPhone 15 Pro Max.

## Getting files off the phone
- **Files tab → share icon:** AirDrop a scan, probe or take folder (or a whole folder) to the Mac.
- **Finder:** with the phone plugged in, open the phone in the sidebar → Files → ARCapture.
- **Files app:** On My iPhone → ARCapture → Projects.

## Data layout

`Projects/` is the Files tab's root; any folder below it can hold sub-folders plus its own `scans/`, `light/` and `takes/`.

Everything is in ARKit's world frame:
- metres, +Y up (gravity);
- `pose_c2w` is a 4×4 camera-to-world matrix stored column-major (16 numbers);
- the camera looks down −Z, with +X right and +Y up in the **sensor (landscape) orientation**;
- `intrinsics` is a 3×3 column-major matrix in pixels of the stored image.

To get Blender's Z-up world, rotate the ARKit world +90° about X. ARKit's camera axes already match Blender's camera convention.

```
Projects/<folder>/
  scans/scan_001/
    meta.json              world epoch, counts
    mesh.obj               world-space mesh (all mesh anchors)
    mesh_classes.u8        one byte per face: 0 none 1 wall 2 floor 3 ceiling 4 table 5 seat 6 window 7 door
    worldmap.arexperience  ARKit world map (used by Align)
    frames.jsonl           one line per keyframe: pose, intrinsics, exposure, image/depth file names
    images/00000.jpg       full-res RGB keyframes (auto exposure)
    depth/00000.u16        LiDAR depth, uint16 mm, row-major, depth_wh (usually 256×192); .conf.u8 = confidence 0..2
  light/probe_001/
    probe.json             floor point, probe centre, height_above_floor (+ floor_found), EV list, locked base exposure/ISO/WB, target directions
    frames.jsonl           one line per image: target, ev, requested vs reported exposure, pose, intrinsics
    images/t03_ev-6_0011.jpg
  takes/take_001_<label>/
    meta.json              frame count, dropped frames, audio offset, exposure lock, world epoch / aligned scan,
                           zoom (factor, the 9:16 crop it means in upright pixels, lossless limit)
    video.mov              HEVC, sensor orientation (the track carries a 90° display rotation)
    composite.mov          optional ReplayKit capture of the app screen with AR virtual content and visible UI
    frames.jsonl           one line per ARFrame: index, video_frame, depth_index, mask_index, pose, intrinsics, exposure
    depth.u16              concatenated depth frames (index × w × h × 2 bytes)
    depth_conf.u8          concatenated confidence frames
    person_mask.u8         concatenated person-segmentation masks (if supported)
    audio.m4a              mic audio; starts audio_offset_s after the first video frame
```

**Same coordinate frame?** Every capture's `world` block has an `epoch`, which changes whenever tracking resets, and `aligned_scan`:
- Captures that share an epoch, or name the same aligned scan, share coordinates.
- Anything else needs an ICP pass against the scan mesh. Each take's depth is enough for that.

`tools/read_capture.py` loads any of these folders with numpy.

## Known limits / to verify on device
- **Character lighting, not yet checked on device:** the floor reflection (the test floor measured too rough to show one), real objects hiding the character through the LiDAR depth (it builds and runs, but hasn't been looked at), the `character.usdz` path, and a run with the probe properly aligned to the room (lights at their real positions, not treated as distant).
- **Occlusion limits:** LiDAR depth reaches about 5 m and is coarse, so thin things (cables, chair legs) and far objects may not hide the character, and edges are soft where the object and what's behind it are the same colour.
- **Character lighting, not done:** the character doesn't bounce light or colour back onto the room, and Tunto isn't animated.
- **Alignment:** a saved room only counts as aligned after ARKit has actually relocalized, which needs the phone to move and look around. If it never does, **Skip** places the character anyway and the probe's lights are treated as distant.
- **Zoomed viewfinder:** above 1× the preview is the screen-resolution preview magnified, so it looks softer than the recording will.
- **4K plus depth:** the app falls back to the default video format if ARKit rejects 4K with LiDAR depth on this device (a toast says so).
- **Exposure switching speed:** the probe brackets wait until ARKit reports the requested exposure (up to 1.2 s per step). Any image saved after a timeout is flagged `exposure_timeout: true`.
- **Image format:** probe and keyframe images are 8-bit, ISP-processed JPEGs. While exposure is locked (probes and takes) the app switches the camera to a single global tone curve, so brackets scale with exposure; earlier captures were locally tone-mapped (−6 EV came out only ~2–12× darker, not 64×).
- **HDRI:** `python tools/probe_hdri.py <probe folder>` merges the brackets into an equirectangular `probe.hdr`. It measures the real ratio between brackets and prints it next to the nominal one, falling back to ARKit's `exposure_offset` for old, locally tone-mapped probes.
