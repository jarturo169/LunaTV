
from pathlib import Path
import json
from PIL import Image, ImageDraw, ImageFont

ROOT = Path("app/tvos/Assets.xcassets")
BRAND = ROOT / "AppIcon.brandassets"

INFO = {"author": "xcode", "version": 1}


def save_json(folder, **data):
    folder.mkdir(parents=True, exist_ok=True)
    data["info"] = INFO

    (folder / "Contents.json").write_text(
        json.dumps(data, indent=2)
    )


def artwork(width, height, layer):
    if layer == "Back":
        image = Image.new("RGB", (width, height))

        draw = ImageDraw.Draw(image)

        for y in range(height):
            t = y / height
            color = (
                int(65 - 45 * t),
                int(37 - 23 * t),
                int(120 - 80 * t)
            )
            draw.line((0, y, width, y), fill=color)

        return image

    image = Image.new("RGBA", (width, height))
    draw = ImageDraw.Draw(image)

    cx = width / 2
    cy = height * 0.37
    r = height * 0.22

    draw.ellipse(
        (cx-r, cy-r, cx+r, cy+r),
        fill="#C5AEFF"
    )

    draw.ellipse(
        (cx-r*0.35, cy-r*1.25,
         cx+r*1.35, cy+r*0.45),
        fill=(0, 0, 0, 0)
    )

    font = ImageFont.load_default(
        size=int(height * 0.18)
    )

    draw.text(
        (cx, height * 0.76),
        "LunaTV",
        font=font,
        fill="white",
        anchor="mm"
    )

    return image


def create_stack(name, width, height, scales):
    stack = BRAND / (name + ".imagestack")

    layers = ["Front", "Back"]

    save_json(
        stack,
        layers=[
            {"filename": x + ".imagestacklayer"}
            for x in layers
        ]
    )

    for layer in layers:
        folder = stack / (layer + ".imagestacklayer")
        save_json(folder)

        imageset = folder / "Content.imageset"
        imageset.mkdir(parents=True, exist_ok=True)

        entries = []

        for scale in scales:
            filename = f"image@{scale}x.png"

            artwork(
                width * scale,
                height * scale,
                layer
            ).save(imageset / filename)

            entries.append({
                "idiom": "tv",
                "filename": filename,
                "scale": f"{scale}x"
            })

        save_json(imageset, images=entries)


save_json(ROOT)

save_json(
    BRAND,
    assets=[
        {
            "filename": "App Icon.imagestack",
            "idiom": "tv",
            "role": "primary-app-icon",
            "size": "400x240"
        },
        {
            "filename": "App Icon - App Store.imagestack",
            "idiom": "tv",
            "role": "primary-app-icon",
            "size": "1280x768"
        }
    ]
)

create_stack("App Icon", 400, 240, [1, 2])

create_stack(
    "App Icon - App Store",
    1280, 768, [1]
)

print("LunaTV icons generated successfully")
