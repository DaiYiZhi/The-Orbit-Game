"""Run inside Autodesk Fusion's Scripts and Add-Ins dialog."""
import json
import os
from pathlib import Path
import tempfile


def _tag(obj, key):
    if obj is None:
        return ""
    attr = obj.attributes.itemByName("TheOrbitGame", key)
    return attr.value if attr else ""


def _matrix(transform):
    # Fusion's internal distances are cm. The file uses column-major SI matrices.
    if transform is None:
        return [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    return [
        transform.getCell(row, col) * (.01 if col == 3 and row < 3 else 1)
        for col in range(4) for row in range(4)
    ]


def _objects(root):
    definitions = {}
    total = 0

    def collect(component, occurrence=None):
        nonlocal total
        path = occurrence.fullPathName if occurrence else root.name
        # Token equality is only used for grouping occurrences during this export.
        # Persistent reimport uses explicit IDs or the assembly hierarchy.
        ref = definitions.setdefault(component.entityToken, len(definitions))
        location = _matrix(occurrence.transform2 if occurrence else None)
        for i, body in enumerate(component.bRepBodies):
            if not body.isVisible or not body.isSolid:
                continue
            mesh = body.meshManager.createMeshCalculator().calculate()
            if not mesh or not mesh.triangleCount:
                raise ValueError("Cannot tessellate " + path + "/" + body.name)
            total += mesh.triangleCount
            if total > 1_000_000:
                raise ValueError("Assembly exceeds one million triangles")
            occurrence_id = _tag(occurrence, "id")
            body_id = _tag(body, "id") or body.name
            coordinates = getattr(mesh, "nodeCoordinatesAsDouble", None)
            if coordinates is None:
                coordinates = (v for p in mesh.nodeCoordinates for v in (p.x, p.y, p.z))
            yield {
                "name": body.name,
                "id": (occurrence_id + "/" + body_id) if occurrence_id else "",
                "definition": f"component_{ref}_body_{i}",
                "type": _tag(body, "type") or _tag(occurrence, "type") or _tag(component, "type"),
                "branch": path.split("+"),
                "matrix": location,
                "positions": [v * .01 for v in coordinates],
                "indices": list(mesh.nodeIndices),
            }

    yield from collect(root)
    for occurrence in root.allOccurrences:
        if occurrence.isVisible:
            yield from collect(occurrence.component, occurrence)


def export(root, target):
    target = Path(target)
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tmp:
        staging = Path(tmp.name)
    try:
        with staging.open("w", encoding="utf-8") as output:
            output.write('{"schema":"the_orbit_game.cad.v1","units":"m","objects":[')
            n = 0
            for n, obj in enumerate(_objects(root), 1):
                if n > 4096:
                    raise ValueError("Too many solids")
                if n > 1:
                    output.write(",")
                json.dump(obj, output, separators=(",", ":"), ensure_ascii=False, allow_nan=False)
            if not n:
                raise ValueError("No visible solids in this design")
            output.write("]}")
        if staging.stat().st_size > 64 << 20:
            raise ValueError("Model exceeds 64 MiB. Simplify the assembly first.")
        os.replace(staging, target)
        return n
    finally:
        staging.unlink(missing_ok=True)


def run(context):
    import adsk.core
    import adsk.fusion
    app = adsk.core.Application.get()
    ui = app.userInterface
    try:
        design = adsk.fusion.Design.cast(app.activeProduct)
        if not design:
            ui.messageBox("请先打开 Fusion 设计并切换到设计工作区。")
            return
        dialog = ui.createFileDialog()
        dialog.title = "导出 The Orbit Game 装配体"
        dialog.filter = "Orbit CAD (*.togcad)"
        if dialog.showSave() != adsk.core.DialogResults.DialogOK:
            return
        filename = str(Path(dialog.filename).with_suffix(".togcad"))
        if Path(filename).exists() and ui.messageBox(
            filename + "\n覆盖已有文件？", "OrbitShip", adsk.core.MessageBoxButtonTypes.YesNoButtonType
        ) != adsk.core.DialogResults.DialogYes:
            return
        count = export(design.rootComponent, filename)
        ui.messageBox(f"已导出 {count} 个实体。\n{filename}")
    except Exception as exc:
        ui.messageBox("导出失败。\n" + str(exc))
