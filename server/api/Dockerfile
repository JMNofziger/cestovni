FROM node:22-alpine
WORKDIR /app
COPY server/api/package.json server/api/package-lock.json ./
RUN npm ci --omit=dev
COPY server/api/src/ src/
COPY server/api/scripts/ scripts/
COPY db/migrations/ db/migrations/
COPY server/api/test-support/ test-support/
ENV MIGRATIONS_DIR=/app/db/migrations
USER node
EXPOSE 8080
CMD ["node", "src/server.js"]
