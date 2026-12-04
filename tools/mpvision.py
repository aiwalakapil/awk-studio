"""mpvision: person matte video + face track with MediaPipe (Windows / Linux / any Mac).

    python mpvision.py IN.mp4 OUT_mask.mp4 OUT_faces.json [--fast]

Same outputs as tools/awkvision (Apple Vision), so every skill works unchanged:
  OUT_mask.mp4   white = person, black = background, same size/fps as IN (H.264)
  OUT_faces.json {"w":W,"h":H,"fps":F,"frames":N,"faces":[[t,x,y,w,h] | [t] ...]}  (x,y = top-left, pixels)

Needs: pip install mediapipe numpy, and ffmpeg on PATH. Models (~1 MB) download once to ~/.awk/models.
"""
import json, subprocess, sys, urllib.request
from pathlib import Path

import numpy as np
import mediapipe as mp
from mediapipe.tasks.python import BaseOptions, vision

MODELS = {
    "seg": "https://storage.googleapis.com/mediapipe-models/image_segmenter/selfie_multiclass_256x256/float32/latest/selfie_multiclass_256x256.tflite",
    "face": "https://storage.googleapis.com/mediapipe-models/face_detector/blaze_face_short_range/float16/latest/blaze_face_short_range.tflite",
}


def model(name):
    d = Path.home() / ".awk" / "models"; d.mkdir(parents=True, exist_ok=True)
    p = d / MODELS[name].rsplit("/", 1)[1]
    if not p.exists():
        print("downloading", p.name)
        tmp = p.with_suffix(".part")
        urllib.request.urlretrieve(MODELS[name], tmp)
        tmp.replace(p)
    return str(p)


def detect(det, rgb, ox=0, oy=0):
    img = mp.Image(image_format=mp.ImageFormat.SRGB, data=np.ascontiguousarray(rgb))
    dets = det.detect(img).detections
    if not dets:
        return None
    b = max(dets, key=lambda d: d.bounding_box.width).bounding_box
    return [float(b.origin_x + ox), float(b.origin_y + oy), float(b.width), float(b.height)]


def find_face(det, frame, matte):
    """The face model sees a 128 px image, so a small face in a wide or full-body shot is missed.
    Look first in a square around the head (top of the person matte), then in the whole frame."""
    H, W = matte.shape
    rows = np.where(matte.max(1) > 0.5)[0]
    if len(rows):
        top = int(rows[0]); band = matte[top:top + max(8, H // 8)]
        cols = np.where(band.max(0) > 0.5)[0]
        if len(cols):
            cx = (cols[0] + cols[-1]) / 2; side = int(min(W, H, max(96, 2.4 * (cols[-1] - cols[0] + 1))))
            x0 = int(max(0, min(W - side, cx - side / 2))); y0 = int(max(0, min(H - side, top - side * 0.15)))
            f = detect(det, frame[y0:y0 + side, x0:x0 + side], x0, y0)
            if f:
                return f
    return detect(det, frame)


def probe(src):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                          "stream=width,height,r_frame_rate", "-of", "json", src],
                         capture_output=True, text=True, check=True).stdout
    st = json.loads(out)["streams"][0]
    num, den = st["r_frame_rate"].split("/")
    return st["width"], st["height"], (float(num) / float(den)) if float(den) else 30.0


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) < 3:
        sys.exit("usage: mpvision.py IN OUT_mask.mp4 OUT_faces.json [--fast]")
    src, mask_out, faces_out = args[:3]
    fast = "--fast" in sys.argv
    W, H, fps = probe(src)

    seg = vision.ImageSegmenter.create_from_options(vision.ImageSegmenterOptions(
        base_options=BaseOptions(model_asset_path=model("seg")), running_mode=vision.RunningMode.VIDEO,
        output_confidence_masks=True, output_category_mask=False))
    det = vision.FaceDetector.create_from_options(vision.FaceDetectorOptions(
        base_options=BaseOptions(model_asset_path=model("face")), running_mode=vision.RunningMode.IMAGE,
        min_detection_confidence=0.5))

    # -noautorotate: same un-rotated frames that Apple's AVAssetReader gives awkvision
    dec = subprocess.Popen(["ffmpeg", "-v", "error", "-noautorotate", "-i", src, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"],
                           stdout=subprocess.PIPE)
    enc = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gray", "-s", f"{W}x{H}",
                            "-r", f"{fps:.6f}", "-i", "-", "-c:v", "libx264", "-preset", "veryfast" if fast else "medium",
                            "-crf", "18", "-pix_fmt", "yuv420p", mask_out], stdin=subprocess.PIPE)
    size = W * H * 3
    faces, n, prev = [], 0, None
    keep = 0.35 if fast else 0.5          # temporal smoothing so the edge does not flicker
    while True:
        buf = dec.stdout.read(size)
        if len(buf) < size:
            break
        frame = np.frombuffer(buf, np.uint8).reshape(H, W, 3)
        image = mp.Image(image_format=mp.ImageFormat.SRGB, data=frame)
        ts = int(round(n * 1000 / fps))
        masks = seg.segment_for_video(image, ts).confidence_masks
        conf = 1.0 - masks[0].numpy_view()      # class 0 = background; hair, skin and clothes = person
        conf = conf.reshape(conf.shape[0], conf.shape[1])
        if conf.shape != (H, W):            # some builds return the model size; scale up
            ys = (np.arange(H) * conf.shape[0] // H); xs = (np.arange(W) * conf.shape[1] // W)
            conf = conf[ys][:, xs]
        prev = conf if prev is None else keep * prev + (1 - keep) * conf
        m = np.clip((prev - 0.35) / 0.3, 0, 1)   # soft but solid edge, like Apple's matte
        enc.stdin.write((m * 255).astype(np.uint8).tobytes())
        if n % 3 == 0:
            t = n / fps
            f = find_face(det, frame, m)
            faces.append([t, *f] if f else [t])
        n += 1
        if n % 150 == 0:
            print("frames", n, flush=True)
    dec.wait(); enc.stdin.close(); enc.wait()
    Path(faces_out).write_text(json.dumps({"w": W, "h": H, "fps": fps, "frames": n, "faces": faces}))
    print("done", n, "frames", "ok" if enc.returncode == 0 else "mask encode failed")
    if enc.returncode != 0 or n == 0:
        sys.exit(1)


if __name__ == "__main__":
    main()
