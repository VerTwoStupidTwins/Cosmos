<p align="center"><img src="../../../assets/hosts/nabu/nabu.png" alt="Nabu" width="320"></p>

# nabu

The LLM server, named for the Mesopotamian god of scribes and wisdom.

**Hardware:** ASUS WS C422 SAGE/10G, Xeon W-2145, 128 GB ECC

| GPU | Memory | Backend |
| --- | --- | --- |
| 2× Tesla P100 | 16 GB HBM2 each | CUDA (Kmic-68's P100 fork of llama.cpp) |
| Radeon RX 7900 XT | 20 GB | Radiance (ROCm) |

## What it runs

- **Radiance:** chat, helper and vision share Qwen4 on the 7900 XT, in a container behind llama-swap
  ([`radiance.nix`](../../llm/radiance.nix))
- **CPU inference:** decision, embedding and reranking through llama.cpp, and English voice messages through
  Whisper Medium.en ([`llm.nix`](llm.nix)). Both P100s are free for image generation.
- **Subtitles:** Qwen4 translates lines from Nisaba over the existing CosmosSubtitles policy ([`subtitles.nix`](subtitles.nix)).
- **Speech:** Kokoro 82M with British Emma on CPU ([`speech.py`](speech.py))

Power limits keep the three cards in budget on a 1200 W supply. The P100s' shroud fan follows their temperature from
the board's fan header.

**Backups:** home, the benchmark records and the previous Qwen voice clip. The model weights can be downloaded again.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
