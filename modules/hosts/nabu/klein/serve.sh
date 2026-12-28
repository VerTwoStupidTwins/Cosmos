# The 4claps build at 47b651df67e63310dd8973fd6b5d5191203a94dc adds the tp backend.
# Pin the local image because upstream sd.cpp cannot run this tensor split.
image=f41d67dffdce94d2fe5c02e9a010a4c246a95e45770bed6a8ac01273f06c133f
models="$HOME/p100-test/models"
encoder="${KLEIN_ENCODER:-flux2-klein-9b-uncensored-q4_k_m.gguf}"
# The symlinks under opengl-driver point outside the container after a driver update.
driver=$(realpath -e /run/opengl-driver/lib/libcuda.so.1)

# A cold rootless start needs the setuid newuidmap and newgidmap wrappers.
export PATH="/run/wrappers/bin:$PATH"

exec podman run --rm --log-driver=none --pull=never --name klein \
  --cidfile "$RUNTIME_DIRECTORY/container.cid" --stop-timeout 5 \
  --publish 127.0.0.1:7860:7860 --shm-size 1g --group-add keep-groups \
  --device /dev/nvidia0 --device /dev/nvidia1 --device /dev/nvidiactl --device /dev/nvidia-uvm \
  -v "${driver%/*}:/driver:ro" -e LD_LIBRARY_PATH=/driver:/usr/local/cuda/lib64 \
  -v "$models:/m:ro" -e SD_TP_DEVICES=CUDA0,CUDA1 \
  "$image" --listen-ip 0.0.0.0 --listen-port 7860 \
  --diffusion-model /m/flux-2-klein-9b-F16.gguf --llm "/m/$encoder" --vae /m/flux2-vae.safetensors \
  --auto-fit off --backend all=cuda0,diffusion=tp,te=cuda1 \
  --width 1024 --height 1024 --steps 4 --cfg-scale 1 --sampling-method euler
