all:
	$(MAKE) -C spin
	$(MAKE) -C mutex

check: all
	$(MAKE) -C spin check
	$(MAKE) -C mutex check

clean:
	$(MAKE) -C spin clean
	$(MAKE) -C mutex clean

.PHONY: all check clean
