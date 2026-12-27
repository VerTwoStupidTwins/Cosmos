<p align="center"><img src="../../../assets/hosts/nabu/nabu.png" alt="Nabu" width="320"></p>

# nabu

The LLM server, named for the Mesopotamian god of scribes and wisdom.

**Hardware:** ASUS WS C422 SAGE/10G, Xeon W-2145, 128 GB ECC

| GPU | Memory | Backend |
| --- | --- | --- |
| 2× Tesla P100 | 16 GB HBM2 each | Klein 9B (4claps sd.cpp, CUDA) |
| Radeon RX 7900 XT | 20 GB | Radiance (ROCm) |

## What it runs

- **Radiance:** chat, helper and vision share Qwen4 on the 7900 XT, in a container behind llama-swap
  ([`radiance.nix`](../../llm/radiance.nix))
- **CPU inference:** decision, embedding and reranking through llama.cpp, and English voice messages through
  Whisper Medium.en ([`llm.nix`](llm.nix)).
- **Images:** [Klein 9B](klein.nix) runs on demand across both P100s with a quantized Qwen3 8B encoder on the second card.
- **Subtitles:** Qwen4 translates lines from Nisaba over the existing CosmosSubtitles policy ([`subtitles.nix`](subtitles.nix)).
- **Speech:** Kokoro 82M with British Emma on CPU ([`speech.py`](speech.py))

Power limits keep the three cards in budget on a 1200 W supply. The P100s' shroud fan follows their temperature from
the board's fan header.

**Backups:** home, the benchmark records and the previous Qwen voice clip. The model weights can be downloaded again.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Image generation

Run `systemctl --user start klein` as the user who built the rootless Podman image.
The API listens on localhost only. From a workstation, forward it with
`ssh -N -L 7860:127.0.0.1:7860 nabu`. In another terminal with curl and jq, try

```sh
curl -fsS http://127.0.0.1:7860/sdapi/v1/txt2img -H 'Content-Type: application/json' \
  -d '{"prompt":"watercolor of a fox in autumn","width":1024,"height":1024,"steps":4,"cfg_scale":1,"sampler_name":"euler"}' \
  | jq -er '.images[0]' | base64 -d > fox.png
```

Stop with `systemctl --user stop klein` before other GPU tests. The unit uses the existing local image and
read-only weights in `~/p100-test/models`, excluded from restic. It downloads nothing at startup.
The [launcher](klein/serve.sh) records the exact filenames and local image ID. To restore the setup:

- Build the [4claps sdcpp directory](https://github.com/4claps/tesla-p100-comfyui-imagegen/tree/47b651df67e63310dd8973fd6b5d5191203a94dc/sdcpp)
  with rootless Podman, qualifying the CUDA base image with `docker.io/`. Update the launcher with the new image ID.
- Restore the [FP16 diffusion model](https://huggingface.co/unsloth/FLUX.2-klein-9B-GGUF/tree/6db9b2d0479c98795589c94c9beef5cc818c6966),
  [VAE](https://huggingface.co/Comfy-Org/Flux-2-Klein-4B/tree/5b3abca5c0dc1ecd4eaf3340868d09063fc1c965/split_files/vae)
  and [gated Q4_K_M encoder](https://huggingface.co/ponpoke/flux2-klein-9b-uncensored-text-encoder).
  For the original encoder, set `Environment=KLEIN_ENCODER=Qwen3-8B-Q4_K_S.gguf` under `[Service]` in
  `systemctl --user edit klein` and restart the unit.
