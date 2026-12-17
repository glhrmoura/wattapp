package main

import (
	"bytes"
	"errors"
	"image"
	"image/color"
	"image/gif"

	"github.com/gen2brain/webp"
	"golang.org/x/image/draw"
)

const (
	stickerSide        = 512
	animatedStickerMax = 900 * 1024
	staticStickerMax   = 200 * 1024
	maxStickerFrames   = 120
	minStickerFPS      = 12
)

func isGIF(data []byte) bool {
	return len(data) > 6 && (string(data[:6]) == "GIF89a" || string(data[:6]) == "GIF87a")
}

func opaqueBounds(img image.Image, acc image.Rectangle) image.Rectangle {
	b := img.Bounds()
	nrgba, ok := img.(*image.NRGBA)
	for y := b.Min.Y; y < b.Max.Y; y++ {
		for x := b.Min.X; x < b.Max.X; x++ {
			var alpha uint32
			if ok {
				alpha = uint32(nrgba.Pix[nrgba.PixOffset(x, y)+3])
			} else {
				_, _, _, a := img.At(x, y).RGBA()
				alpha = a >> 8
			}
			if alpha > 8 {
				acc = acc.Union(image.Rect(x, y, x+1, y+1))
			}
		}
	}
	return acc
}

func trimmedBounds(frames []image.Image) image.Rectangle {
	if len(frames) == 0 {
		return image.Rectangle{}
	}
	var acc image.Rectangle
	for _, f := range frames {
		acc = opaqueBounds(f, acc)
	}
	if acc.Empty() {
		return frames[0].Bounds()
	}
	return acc
}

func fitSticker(src image.Image, crop image.Rectangle) *image.NRGBA {
	canvas := image.NewNRGBA(image.Rect(0, 0, stickerSide, stickerSide))
	scale := min(float64(stickerSide)/float64(max(crop.Dx(), 1)), float64(stickerSide)/float64(max(crop.Dy(), 1)))
	w := min(max(int(float64(crop.Dx())*scale+0.5), 1), stickerSide)
	h := min(max(int(float64(crop.Dy())*scale+0.5), 1), stickerSide)
	x, y := (stickerSide-w)/2, (stickerSide-h)/2
	draw.CatmullRom.Scale(canvas, image.Rect(x, y, x+w, y+h), src, crop, draw.Over, nil)
	return canvas
}

func gifFrames(g *gif.GIF) ([]image.Image, []int) {
	bounds := image.Rect(0, 0, g.Config.Width, g.Config.Height)
	if bounds.Empty() && len(g.Image) > 0 {
		bounds = g.Image[0].Bounds()
	}
	canvas := image.NewNRGBA(bounds)
	frames := make([]image.Image, 0, len(g.Image))
	delays := make([]int, 0, len(g.Image))
	for i, frame := range g.Image {
		var previous *image.NRGBA
		disposal := byte(0)
		if i < len(g.Disposal) {
			disposal = g.Disposal[i]
		}
		if disposal == gif.DisposalPrevious {
			previous = image.NewNRGBA(bounds)
			copy(previous.Pix, canvas.Pix)
		}
		draw.Draw(canvas, frame.Bounds(), frame, frame.Bounds().Min, draw.Over)
		snapshot := image.NewNRGBA(bounds)
		copy(snapshot.Pix, canvas.Pix)
		frames = append(frames, snapshot)
		delay := 100
		if i < len(g.Delay) && g.Delay[i] >= 2 {
			delay = g.Delay[i] * 10
		}
		delays = append(delays, delay)
		switch disposal {
		case gif.DisposalBackground:
			draw.Draw(canvas, frame.Bounds(), image.NewUniform(color.Transparent), image.Point{}, draw.Src)
		case gif.DisposalPrevious:
			copy(canvas.Pix, previous.Pix)
		}
	}
	return frames, delays
}

func pickFrames(frames []image.Image, delays []int, step int) ([]image.Image, []int) {
	outFrames := make([]image.Image, 0, len(frames)/step+1)
	outDelays := make([]int, 0, len(frames)/step+1)
	for i := 0; i < len(frames); i += step {
		total := 0
		for j := i; j < min(i+step, len(frames)); j++ {
			total += delays[j]
		}
		outFrames = append(outFrames, frames[i])
		outDelays = append(outDelays, total)
	}
	return outFrames, outDelays
}

func encodeAnimated(frames []image.Image, delays []int, quality int) ([]byte, error) {
	var buf bytes.Buffer
	if err := webp.EncodeAll(&buf, &webp.WEBP{Image: frames, Delay: delays}, webp.Options{Quality: quality, Method: 2}); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func animatedSticker(g *gif.GIF) ([]byte, error) {
	raw, rawDelays := gifFrames(g)
	if len(raw) == 0 {
		return nil, errors.New("gif sem quadros")
	}
	crop := trimmedBounds(raw)
	fitted := map[image.Image]image.Image{}
	fit := func(frames []image.Image) []image.Image {
		out := make([]image.Image, len(frames))
		for i, f := range frames {
			if cached, ok := fitted[f]; ok {
				out[i] = cached
				continue
			}
			out[i] = fitSticker(f, crop)
			fitted[f] = out[i]
		}
		return out
	}
	total := 0
	for _, d := range rawDelays {
		total += d
	}
	fps := float64(len(raw)) * 1000 / float64(max(total, 1))
	maxStep := max(int(fps/minStickerFPS), 1)
	choose := func(count int) ([]image.Image, []int) {
		count = max(count, 1)
		step := (len(raw) + count - 1) / count
		if step <= maxStep {
			return pickFrames(raw, rawDelays, step)
		}
		frames, delays := pickFrames(raw, rawDelays, maxStep)
		return frames[:min(count, len(frames))], delays[:min(count, len(delays))]
	}
	frames, delays := choose(maxStickerFrames)
	out, err := encodeAnimated(fit(frames), delays, 70)
	if err != nil || len(out) <= animatedStickerMax {
		return out, err
	}
	out, err = encodeAnimated(fit(frames), delays, 45)
	if err != nil || len(out) <= animatedStickerMax {
		return out, err
	}
	const lowQuality = 30
	out, err = encodeAnimated(fit(frames), delays, lowQuality)
	for err == nil && len(out) > animatedStickerMax && len(frames) > 8 {
		target := int(float64(len(frames)) * float64(animatedStickerMax) * 0.92 / float64(len(out)))
		frames, delays = choose(min(target, len(frames)-1))
		out, err = encodeAnimated(fit(frames), delays, lowQuality)
	}
	return out, err
}

func staticSticker(img image.Image) ([]byte, error) {
	sticker := fitSticker(img, trimmedBounds([]image.Image{img}))
	var out []byte
	for _, quality := range []int{90, 80, 65, 50} {
		var buf bytes.Buffer
		if err := webp.Encode(&buf, sticker, webp.Options{Quality: quality, Method: 4}); err != nil {
			return nil, err
		}
		out = buf.Bytes()
		if len(out) <= staticStickerMax {
			break
		}
	}
	return out, nil
}
