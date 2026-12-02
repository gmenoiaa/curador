# SFace (reconhecimento facial)

- Origem: OpenCV Zoo — `models/face_recognition_sface/face_recognition_sface_2021dec.onnx`
- Licença: Apache 2.0 (ver `LICENSE`)
- O arquivo ONNX original (38 MB) não fica no repositório; baixe de
  https://github.com/opencv/opencv_zoo/raw/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx
- SHA-256 do ONNX: `0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79`
- `Curador/SFace.mlpackage` é a conversão para Core ML feita por `convert.py`
  (ONNX → PyTorch via onnx2torch → Core ML via coremltools). A saída confere com a do ONNX.

Entrada: rosto alinhado 112×112, RGB, valores 0–255, formato NCHW. Saída: vetor de 128 números.

Para refazer a conversão (Python 3.11):

    pip install "torch==2.5.1" "coremltools==8.1" onnx onnx2torch onnxruntime "numpy<2"
    python convert.py face_recognition_sface_2021dec.onnx SFace.mlpackage
