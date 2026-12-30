# Use Node.js 24 on Alpine Linux
FROM node:24-alpine

# Set the working directory inside the container
WORKDIR /app

# Copy dependency manifests
COPY package*.json ./

# Install production dependencies
RUN npm ci --omit=dev

# Copy application source with correct ownership
COPY --chown=node:node src ./src

# Run the application as a non-root user
USER node

# Application port
EXPOSE 5000

# Start the backend
CMD ["npm", "start"]