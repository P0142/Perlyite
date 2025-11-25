all: clean
	@ echo "    * Building perlyite_agent plugin"
	@ mkdir dist
	@ cp config.json ax_config.axs ./dist/
	@ cp -r src_perlyite ./dist/
	@ go build -buildmode=plugin -ldflags="-s -w" -o ./dist/perlyite_agent.so pl_main.go pl_agent.go
	@ echo "      done..."

clean:
	@ rm -rf dist
