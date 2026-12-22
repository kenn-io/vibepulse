.PHONY: help clean

help:
	@echo "make clean - Remove local build artifacts and dependencies"

clean:
	rm -rf .build dist
