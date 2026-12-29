# The 4claps build at 47b651df67e63310dd8973fd6b5d5191203a94dc adds the tp backend.
# Pin the local image because upstream sd.cpp cannot run this tensor split.
image=f41d67dffdce94d2fe5c02e9a010a4c246a95e45770bed6a8ac01273f06c133f
models="$HOME/p100-test/models"
encoder="${KLEIN_ENCODER:-flux2-klein-9b-uncensored-q4_k_m.gguf}"
# The symlinks under opengl-driver point outside the container after a driver update.
driver=$(realpath -e /run/opengl-driver/lib/libcuda.so.1)

# A cold rootless start needs the setuid newuidmap and newgidmap wrappers.
export PATH="/run/wrappers/bin:$PATH"

model=$1
port=$2
devices=(--device /dev/nvidia0)
backend=all=cuda0
case "$model" in
  anima)
    weights=(--eager-load --diffusion-model /m/anima-aesthetic-v1.1.safetensors
      --llm /m/qwen_3_06b_base.safetensors --vae /m/qwen_image_vae.safetensors) ;;
  chroma|moss)
    devices+=(--device /dev/nvidia1)
    backend=all=cuda0,te=cuda1
    if [[ $model == chroma ]]; then
      weights=(--eager-load --diffusion-model /m/Chroma1-HD-Q6_K.gguf
        --t5xxl /m/t5-v1_1-xxl-encoder-Q8_0.gguf --vae /m/ae.safetensors)
    else
      # The encoder's embedded tokenizer differs from the one MOSS trained with.
      test -s "$models/moss/lora.safetensors"
      weights=(--eager-load --diffusion-model /m/moss/MOSS-Image-SFT-Q8_0.gguf
        --llm /m/moss/Qwen3.5-9B-Q8_0.gguf --vae /m/moss/diffusion_pytorch_model.safetensors
        --tokenizer /m/moss/tokenizer.json --lora-model-dir /m/moss --lora-apply-mode at_runtime)
    fi ;;
  klein|zimage)
    devices+=(--device /dev/nvidia1 -e "SD_TP_DEVICES=CUDA0,CUDA1")
    backend=all=cuda0,diffusion=tp,te=cuda1
    if [[ $model == klein ]]; then
      weights=(--diffusion-model /m/flux-2-klein-9b-F16.gguf --llm "/m/$encoder" --vae /m/flux2-vae.safetensors)
    else
      devices+=(-e SD_ZIMAGE_OUT_PREC_F32=1)
      weights=(--diffusion-model /m/z_image_turbo_bf16.safetensors --llm /m/qwen_3_4b.safetensors --vae /m/ae.safetensors --type f16)
    fi ;;
  animagine) weights=(-m /m/animagine-xl-4.0-opt.safetensors) ;;
  animagine31) weights=(-m /m/animagine-xl-3.1.safetensors) ;;
  noobai) weights=(-m /m/NoobAI-XL-v1.1.safetensors) ;;
  bigasp) weights=(-m /m/cuwm1gxo-complete-20241024a.safetensors) ;;
  realistic-vision) weights=(-m /m/Realistic_Vision_V6.0_NV_B1_fp16.safetensors --vae /m/vae-ft-mse-840000-ema-pruned.safetensors) ;;
  realvis) weights=(-m /m/RealVisXL_V5.0_fp16.safetensors) ;;
  pony) weights=(-m /m/realismByStableYogi_ponyV3VAE.safetensors) ;;
  lustify) weights=(-m /m/lustifySDXLNSFWSFW_v20.safetensors) ;;
  *) exit 2 ;;
esac

# The previous adapter can exit several seconds before Podman has freed its VRAM.
exec flock -F -w 45 "$XDG_RUNTIME_DIR/p100-images.lock" \
  podman run --rm --log-driver=none --pull=never --name "$model" \
  --cidfile "$RUNTIME_DIRECTORY/container.cid" --stop-timeout 5 \
  --publish "127.0.0.1:$port:7860" --shm-size 1g --group-add keep-groups \
  "${devices[@]}" --device /dev/nvidiactl --device /dev/nvidia-uvm \
  -v "${driver%/*}:/driver:ro" -e LD_LIBRARY_PATH=/driver:/usr/local/cuda/lib64 \
  -v "$models:/m:ro" "$image" --listen-ip 0.0.0.0 --listen-port 7860 \
  "${weights[@]}" --auto-fit off --backend "$backend"
