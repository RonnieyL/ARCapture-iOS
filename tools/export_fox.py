"""Run with Blender 4.5: blender -b --python-exit-code 1 --python tools/export_fox.py -- path/to/animal_fox.glb"""

import math
from pathlib import Path
import sys

import bpy


def main():
    source = Path(sys.argv[sys.argv.index("--") + 1]).resolve(strict=True)
    output = Path(__file__).resolve().parents[1] / "ARCapture/Sources/CharacterAssets"
    output.mkdir(parents=True, exist_ok=True)

    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.fps = 30
    bpy.ops.import_scene.gltf(filepath=str(source))
    rig = bpy.data.objects["fox"]
    mesh = bpy.data.objects["fox_LOD1"]
    tracks = rig.animation_data.nla_tracks

    bpy.ops.object.select_all(action="DESELECT")
    rig.select_set(True)
    mesh.select_set(True)
    bpy.context.view_layer.objects.active = rig

    for clip, filename in (("idle", "CharacterIdle.usdz"), ("walk", "CharacterWalk.usdz")):
        strip = tracks[clip].strips[0]
        rig.animation_data.action = strip.action
        rig.animation_data.action_slot = strip.action_slot
        scene.frame_start = round(strip.frame_start)
        scene.frame_end = math.floor(strip.frame_end + 0.001)
        scene.frame_set(scene.frame_start)
        result = bpy.ops.wm.usd_export(
            filepath=str(output / filename),
            selected_objects_only=True,
            export_animation=True,
            export_armatures=True,
            export_shapekeys=False,
            export_materials=True,
            generate_preview_surface=True,
            export_textures=True,
            convert_orientation=True,
            export_global_forward_selection="NEGATIVE_Z",
            export_global_up_selection="Y",
            root_prim_path="/Fox",
        )
        if "FINISHED" not in result:
            raise RuntimeError(f"USDZ export failed for {clip}")


if __name__ == "__main__":
    main()
