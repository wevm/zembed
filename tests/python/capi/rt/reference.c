/* The oracle's entry point: the test program on the host's libc and libc++. */
int capi_rt_test(void);

int main(void)
{
	return capi_rt_test();
}
