FROM node:20-alpine
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts --omit=dev --no-audit --no-fund
COPY server.js ./
COPY src ./src
ENV PORT=8080
ENV TRIAL_STORE=cloudbase
EXPOSE 8080
CMD ["node", "server.js"]
