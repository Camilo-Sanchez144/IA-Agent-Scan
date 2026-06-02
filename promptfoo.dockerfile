FROM node:22-slim

# 1. Instalar herramientas del sistema (Debian)
RUN apt-get update && apt-get install -y \
    bash \
    curl \
    jq \
    git \
    python3 \
    python3-pip \
    && rm -rf /var/lib/apt/lists/*

# 2. Instalar promptfoo globalmente en el sistema
RUN npm install -g promptfoo@latest

RUN pip3 install --break-system-packages openai

# 3. Configurar el espacio de trabajo
WORKDIR /app
RUN mkdir -p /app/output

# 4. Copiar y dar permisos al script de n8n
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

# 5. Ejecutar de forma segura con Bash
ENTRYPOINT ["/bin/bash", "/app/entrypoint.sh"]