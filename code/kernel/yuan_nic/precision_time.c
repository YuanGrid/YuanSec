// SPDX-License-Identifier: GPL-2.0
/*
 * precision_time.c - PTP 硬件时钟（PHC）
 *
 * 基于 Linux 内核 Intel ixgbe 驱动 drivers/net/ethernet/intel/ixgbe/ixgbe_ptp.c 移植，
 * 原代码 Copyright(c) 1999 - 2018 Intel Corporation，GPL-2.0。
 * 修改部分 Copyright (c) 2026 苏州垣易科技有限公司 (YuanGrid)
 */
#include <linux/version.h>
#include "driver_private.h"
#include <linux/ptp_classify.h>
#include <linux/clocksource.h>


/**
 * ixgbe_ptp_read_hwtime - read raw cycle counter (to be used by time counter)
 * @cc: the cyclecounter structure
 *
 * this function reads the cyclecounter registers and is called by the
 * cyclecounter structure used to construct a ns counter from the
 * arbitrary fixed point registers
 */
static u64 onic_ptp_read_hwtime(
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 16, 0)
	struct cyclecounter *cc)
#else
	const struct cyclecounter *cc)
#endif
{
	struct onic_private *adapter =
		container_of(cc, struct onic_private, hw_cc);
	struct onic_hardware *hw = &adapter->hw;
	u64 stamp = 0;

	stamp |= (u64)onic_read_reg(hw, PTP_SYSTIMEL);
	stamp |= (u64)onic_read_reg(hw, PTP_SYSTIMEH) << 32;

	//todo:临时措施
	stamp = onic_read_reg(hw, 0x001C);
	stamp |= (u64)onic_read_reg(hw, 0x0020) << 32;
	stamp = ktime_to_ns(ktime_get_real());//todo:临时措施

	return stamp;
}

/**
 * onic_ptp_convert_to_hwtstamp - convert register value to hw timestamp
 * @adapter: private adapter structure
 * @hwtstamp: stack timestamp structure
 * @timestamp: unsigned 64bit system time value
 *
 * We need to convert the adapter's RX/TXSTMP registers into a hwtstamp value
 * which can be used by the stack's ptp functions.
 *
 * The lock is used to protect consistency of the cyclecounter and the SYSTIME
 * registers. However, it does not need to protect against the Rx or Tx
 * timestamp registers, as there can't be a new timestamp until the old one is
 * unlatched by reading.
 *
 * In addition to the timestamp in hardware, some controllers need a software
 * overflow cyclecounter, and this function takes this into account as well.
 **/
static void onic_ptp_convert_to_hwtstamp(struct onic_private *adapter,
					  struct skb_shared_hwtstamps *hwtstamp,
					  u64 timestamp)
{
	unsigned long flags;
	//struct timespec64 systime;
	u64 ns;

	//tmp_time = rdtsc();
	memset(hwtstamp, 0, sizeof(*hwtstamp));

	spin_lock_irqsave(&adapter->tmreg_lock, flags);
	ns = timecounter_cyc2time(&adapter->hw_tc, timestamp);
	//ns = timecounter_cyc2time(&adapter->hw_tc, tmp_time);
	spin_unlock_irqrestore(&adapter->tmreg_lock, flags);

	hwtstamp->hwtstamp = ns_to_ktime(ns);
	//hwtstamp->hwtstamp = ktime_get(); //todo:临时措施
}

/**
 * onic_ptp_adjfine
 * @ptp: the ptp clock structure
 * @ppb: parts per billion adjustment from base
 *
 * adjust the frequency of the ptp cycle counter by the
 * indicated ppb from the base frequency.
 */
static int onic_ptp_adjfine(struct ptp_clock_info *ptp, long scaled_ppm)
{
#if 0
	struct onic_private *adapter =
		container_of(ptp, struct onic_private, ptp_caps);
#endif
    //调频精度高，adjfreq:旧接口,调频精度低
    //todo:
    //printk("zc-%s-run\n",__func__);

	return 0;
}

/**
 * onic_ptp_adjtime
 * @ptp: the ptp clock structure
 * @delta: offset to adjust the cycle counter by
 *
 * adjust the timer by resetting the timecounter structure.
 */
static int onic_ptp_adjtime(struct ptp_clock_info *ptp, s64 delta)
{

    //调整时间偏移(跳跃式调整)
    //todo:
    //printk("zc-%s-run\n",__func__);
#if 0
	struct onic_private *adapter =
		container_of(ptp, struct onic_private, ptp_caps);
	unsigned long flags;

    printk("zc-%s-run\n",__func__);
	spin_lock_irqsave(&adapter->tmreg_lock, flags);
	timecounter_adjtime(&adapter->hw_tc, delta);
	spin_unlock_irqrestore(&adapter->tmreg_lock, flags);

	if (adapter->ptp_setup_sdp)
		adapter->ptp_setup_sdp(adapter);
#endif

	return 0;
}

/**
 * onic_ptp_gettimex
 * @ptp: the ptp clock structure
 * @ts: timespec to hold the PHC timestamp
 * @sts: structure to hold the system time before and after reading the PHC
 *
 * read the timecounter and return the correct value on ns,
 * after converting it into a struct timespec.
 */
static int onic_ptp_gettimex(struct ptp_clock_info *ptp,
			      struct timespec64 *ts,
			      struct ptp_system_timestamp *sts)
{
	struct onic_private *adapter =
		container_of(ptp, struct onic_private, ptp_caps);
	struct onic_hardware *hw = &adapter->hw;
	unsigned long flags;
	u64 ns, stamp;
    uint64_t current_time_sec;
    uint64_t time_ns;
	//uint64_t time_ns_hw;
    //获取PHC(Physical Hardware Clock)的当前时间
    //todo:
    //printk("zc-%s-run\n",__func__);

	spin_lock_irqsave(&adapter->tmreg_lock, flags);

    ptp_read_system_prets(sts);
    stamp = onic_read_reg(hw, PTP_SYSTIMEL);
    ptp_read_system_postts(sts);
    stamp |= (u64)onic_read_reg(hw, PTP_SYSTIMEH) << 32;

    current_time_sec = ktime_get_real_seconds();
    time_ns = current_time_sec * NSEC_PER_SEC;
	//time_ns_hw = onic_read_reg(hw, 0x001C);
	//time_ns_hw |= (u64)onic_read_reg(hw, 0x0020) << 32;
	//stamp = time_ns - time_ns_hw; //todo:临时措施
	stamp = time_ns;
	//printk("zc-stamp=%llu\n",stamp);
	if(!(&adapter->hw_tc)) {
		printk("cycle Invalid\n");
		return -1;

	}
	ns = timecounter_cyc2time(&adapter->hw_tc, stamp);

	spin_unlock_irqrestore(&adapter->tmreg_lock, flags);

	*ts = ns_to_timespec64(ns);

	return 0;
}

/**
 * onic_ptp_settime
 * @ptp: the ptp clock structure
 * @ts: the timespec containing the new time for the cycle counter
 *
 * reset the timecounter to use a new base value instead of the kernel
 * wall timer value.
 */
static int onic_ptp_settime(struct ptp_clock_info *ptp,
			     const struct timespec64 *ts)
{
	struct onic_private *adapter =
		container_of(ptp, struct onic_private, ptp_caps);
	unsigned long flags;
	u64 ns = timespec64_to_ns(ts);

    //设置PHC的绝对时间
    //todo:
    //printk("zc-%s-run\n",__func__);

	/* reset the timecounter */
	spin_lock_irqsave(&adapter->tmreg_lock, flags);
	timecounter_init(&adapter->hw_tc, &adapter->hw_cc, ns);
	spin_unlock_irqrestore(&adapter->tmreg_lock, flags);

	return 0;
}


/**
 * onic_ptp_feature_enable
 * @ptp: the ptp clock structure
 * @rq: the requested feature to change
 * @on: whether to enable or disable the feature
 *
 * enable (or disable) ancillary features of the phc subsystem.
 * our driver only supports the PPS feature on the X540
 */
static int onic_ptp_feature_enable(struct ptp_clock_info *ptp,
				    struct ptp_clock_request *rq, int on)
{
	//struct onic_private *adapter =
	//	container_of(ptp, struct onic_private, ptp_caps);

	//启用/禁用时间戳功能(外部引脚,周期性输出,每秒脉冲)
	//todo:
    //printk("zc-%s-run\n",__func__);
#if 0
	/**
	 * When PPS is enabled, unmask the interrupt for the ClockOut
	 * feature, so that the interrupt handler can send the PPS
	 * event when the clock SDP triggers. Clear mask when PPS is
	 * disabled
	 */
	if (rq->type != PTP_CLK_REQ_PPS || !adapter->ptp_setup_sdp)
		return -ENOTSUPP;

	if (on)
		adapter->flags2 |= IXGBE_FLAG2_PTP_PPS_ENABLED;
	else
		adapter->flags2 &= ~IXGBE_FLAG2_PTP_PPS_ENABLED;

	adapter->ptp_setup_sdp(adapter);
#endif
	return 0;
}

static long onic_ptp_create_clock(struct onic_private *adapter)
{
	struct net_device *netdev = adapter->netdev;
	long err;

	/* do nothing if we already have a clock device */
	if (!IS_ERR_OR_NULL(adapter->ptp_clock))
		return 0;

    //printk("zc-%s-run\n",__func__);
    snprintf(adapter->ptp_caps.name, sizeof(adapter->ptp_caps.name), "%s", netdev->name);
    adapter->ptp_caps.owner = THIS_MODULE;
    adapter->ptp_caps.max_adj = 250000000; //todo:最大频率调整范围
    adapter->ptp_caps.n_alarm = 0;
    adapter->ptp_caps.n_ext_ts = 0; //支持的外部时间戳通道数
    adapter->ptp_caps.n_per_out = 0; //支持的周期性输出通道数
    adapter->ptp_caps.pps = 0;
    adapter->ptp_caps.adjfine = onic_ptp_adjfine;
    adapter->ptp_caps.adjtime = onic_ptp_adjtime;
    adapter->ptp_caps.gettimex64 = onic_ptp_gettimex;
    adapter->ptp_caps.settime64 = onic_ptp_settime;
    adapter->ptp_caps.enable = onic_ptp_feature_enable;

	adapter->ptp_clock = ptp_clock_register(&adapter->ptp_caps, &adapter->pdev->dev);
	if (IS_ERR(adapter->ptp_clock)) {
		err = PTR_ERR(adapter->ptp_clock);
		adapter->ptp_clock = NULL;
		dev_err(&adapter->pdev->dev, "ptp_clock_register failed\n");
		return err;
	} else if (adapter->ptp_clock)
		dev_info(&adapter->pdev->dev, "registered PHC device on %s\n", netdev->name);


	return 0;
}


/**
 * onic_ptp_clear_tx_timestamp - utility function to clear Tx timestamp state
 * @adapter: the private adapter structure
 *
 * This function should be called whenever the state related to a Tx timestamp
 * needs to be cleared. This helps ensure that all related bits are reset for
 * the next Tx timestamp event.
 */
static void onic_ptp_clear_tx_timestamp(struct onic_private *adapter)
{
	//struct onic_hardware *hw = &adapter->hw;

    //printk("zc-%s-run\n",__func__);

	//todo:清除TSYNCTXCTL有效位
	if (adapter->ptp_tx_skb) {
		dev_kfree_skb_any(adapter->ptp_tx_skb);
		adapter->ptp_tx_skb = NULL;
	}
	//clear_bit_unlock(__IXGBE_PTP_TX_IN_PROGRESS, &adapter->state); todo:
}


/**
 * onic_ptp_tx_hwtstamp - utility function which checks for TX time stamp
 * @adapter: the private adapter struct
 *
 * if the timestamp is valid, we convert it into the timecounter ns
 * value, then store that result into the shhwtstamps structure which
 * is passed up the network stack
 */
static void onic_ptp_tx_hwtstamp(struct onic_private *adapter)
{
	struct sk_buff *skb = adapter->ptp_tx_skb;
	struct onic_hardware *hw = &adapter->hw;
	struct skb_shared_hwtstamps shhwtstamps;
	u64 regval = 0;

    //printk("zc-%s-run\n",__func__);
	regval |= (u64)onic_read_reg(hw, PTP_TXSTAMPL);
	regval |= (u64)onic_read_reg(hw, PTP_TXSTAMPH) << 32;
	regval = ktime_to_ns(ktime_get_real());//todo:临时措施
	onic_ptp_convert_to_hwtstamp(adapter, &shhwtstamps, regval);

	/* Handle cleanup of the ptp_tx_skb ourselves, and unlock the state
	 * bit prior to notifying the stack via skb_tstamp_tx(). This prevents
	 * well behaved applications from attempting to timestamp again prior
	 * to the lock bit being clear.
	 */
	adapter->ptp_tx_skb = NULL;
	//clear_bit_unlock(__IXGBE_PTP_TX_IN_PROGRESS, &adapter->state); todo:

	/* Notify the stack and then free the skb after we've unlocked */
	skb_tstamp_tx(skb, &shhwtstamps);
	dev_kfree_skb_any(skb);
}

/**
 * onic_ptp_tx_hwtstamp_work
 * @work: pointer to the work struct
 *
 * This work item polls TSYNCTXCTL valid bit to determine when a Tx hardware
 * timestamp has been taken for the current skb. It is necessary, because the
 * descriptor's "done" bit does not correlate with the timestamp event.
 */
static void onic_ptp_tx_hwtstamp_work(struct work_struct *work)
{
	struct onic_private *adapter = container_of(work, struct onic_private,
						     ptp_tx_work);
	//struct onic_hardware *hw = &adapter->hw;
	//bool timeout = time_is_before_jiffies(adapter->ptp_tx_start + 1000);
	u32 val = 0;

    //printk("zc-%s-run\n",__func__);
	/* we have to have a valid skb to poll for a timestamp */
	if (!adapter->ptp_tx_skb) {
		onic_ptp_clear_tx_timestamp(adapter);
		return;
	}

	/* stop polling once we have a valid timestamp */
	//val = IXGBE_READ_REG(hw, PTP_TSYNCTXCTL); //todo:判断时间戳是否有效
	val = ONIC_PTP_TX_HWTSTAMP_VALID; //todo:临时
	if (val & ONIC_PTP_TX_HWTSTAMP_VALID) {
		onic_ptp_tx_hwtstamp(adapter);
		return;
	}

#if 0
	if (timeout) {
		ixgbe_ptp_clear_tx_timestamp(adapter);
		adapter->tx_hwtstamp_timeouts++;
		e_warn(drv, "clearing Tx Timestamp hang\n");
	} else {
		/* reschedule to keep checking if it's not available yet */
		schedule_work(&adapter->ptp_tx_work);
	}
#else
	schedule_work(&adapter->ptp_tx_work);
#endif
}


/**
 * onic_ptp_rx_rgtstamp - utility function which checks for RX time stamp
 * @q_vector: structure containing interrupt and ring information
 * @skb: particular skb to send timestamp with
 *
 * if the timestamp is valid, we convert it into the timecounter ns
 * value, then store that result into the shhwtstamps structure which
 * is passed up the network stack
 */
void onic_ptp_rx_rgtstamp(struct onic_private *adapter,
			   struct sk_buff *skb)
{
	struct onic_hardware *hw;
	u64 regval = 0;
	u32 val;

	/* we cannot process timestamps on a ring without a q_vector */
	if (!adapter)
		return;

	hw = &adapter->hw;

	/* Read the tsyncrxctl register afterwards in order to prevent taking an
	 * I/O hit on every packet.
	 */

	val = onic_read_reg(hw, PTP_TSYNCRXCTL);
	val |= ONIC_PTP_RX_HWTSTAMP_VALID; //todo:临时措施
	if (!(val & ONIC_PTP_RX_HWTSTAMP_VALID))
		return;

	regval |= (u64)onic_read_reg(hw, PTP_RXSTAMPL);
	regval |= (u64)onic_read_reg(hw, PTP_RXSTAMPH ) << 32;

	regval = ktime_to_ns(ktime_get_real());//todo:临时措施
	onic_ptp_convert_to_hwtstamp(adapter, skb_hwtstamps(skb), regval);
}

/**
 * onic_ptp_get_ts_config - get current hardware timestamping configuration
 * @adapter: pointer to adapter structure
 * @ifr: ioctl data
 *
 * This function returns the current timestamping settings. Rather than
 * attempt to deconstruct registers to fill in the values, simply keep a copy
 * of the old settings around, and return a copy when requested.
 */
int onic_ptp_get_ts_config(struct onic_private *adapter, struct ifreq *ifr)
{
	struct hwtstamp_config *config = &adapter->tstamp_config;

	return copy_to_user(ifr->ifr_data, config,
			    sizeof(*config)) ? -EFAULT : 0;
}

/**
 * onic_ptp_set_timestamp_mode - setup the hardware for the requested mode
 * @adapter: the private ixgbe adapter structure
 * @config: the hwtstamp configuration requested
 *
 * Outgoing time stamping can be enabled and disabled. Play nice and
 * disable it when requested, although it shouldn't cause any overhead
 * when no packet needs it. At most one packet in the queue may be
 * marked for time stamping, otherwise it would be impossible to tell
 * for sure to which packet the hardware time stamp belongs.
 *
 * Incoming time stamping has to be configured via the hardware
 * filters. Not all combinations are supported, in particular event
 * type has to be specified. Matching the kind of event packet is
 * not supported, with the exception of "all V2 events regardless of
 * level 2 or 4".
 *
 * Since hardware always timestamps Path delay packets when timestamping V2
 * packets, regardless of the type specified in the register, only use V2
 * Event mode. This more accurately tells the user what the hardware is going
 * to do anyways.
 *
 * Note: this may modify the hwtstamp configuration towards a more general
 * mode, if required to support the specifically requested mode.
 */
static int onic_ptp_set_timestamp_mode(struct onic_private *adapter,
				 struct hwtstamp_config *config)
{
	u32 tx_flag = 1;
	u32 rx_flag = 1;
	u32 adap_flag = adapter->hw_flag;
	u32 val = 0;

	switch (config->tx_type) {
	case HWTSTAMP_TX_OFF:
        //关闭发送时间戳
		tx_flag = 0; //todo:设置硬件寄存器Tx Time Sync control reg
		break;
	case HWTSTAMP_TX_ON:
		break;
	default:
		dev_err(&adapter->pdev->dev, "%s not support tx mode:%d", __func__, config->tx_type);
		return -ERANGE;
	}

	switch (config->rx_filter) {
	case HWTSTAMP_FILTER_NONE:
        //关闭接收时间戳
		rx_flag = 0; //todo:设置硬件寄存器Rx Time Sync control reg

		adap_flag &= ~(ONIC_PTP_RX_HWTSTAMP_ENABLED | ONIC_PTP_RX_HWTSTAMP_TYPE);
		break;

	case HWTSTAMP_FILTER_PTP_V2_EVENT:
	case HWTSTAMP_FILTER_PTP_V2_L2_EVENT:
	case HWTSTAMP_FILTER_PTP_V2_L4_EVENT:
	case HWTSTAMP_FILTER_PTP_V2_SYNC:
	case HWTSTAMP_FILTER_PTP_V2_L2_SYNC:
	case HWTSTAMP_FILTER_PTP_V2_L4_SYNC:
	case HWTSTAMP_FILTER_PTP_V2_DELAY_REQ:
	case HWTSTAMP_FILTER_PTP_V2_L2_DELAY_REQ:
	case HWTSTAMP_FILTER_PTP_V2_L4_DELAY_REQ:
		//todo:设置rx硬件寄存器
		rx_flag |= 0x10; //bit0:enable,bit4:Type of packets to time stamp.
		//保存flag状态,报文处理需要知道是否打时间戳
		config->rx_filter = HWTSTAMP_FILTER_PTP_V2_EVENT;
		adap_flag |= 0x11;
		adap_flag |= (ONIC_PTP_RX_HWTSTAMP_ENABLED | ONIC_PTP_RX_HWTSTAMP_TYPE);

		break;
	default:

		config->rx_filter = HWTSTAMP_FILTER_NONE;
		return -ERANGE;
	}


	/* enable/disable TX */
	val = onic_read_reg(&adapter->hw, PTP_TSYNCTXCTL);
	val &= ~ONIC_PTP_TX_HWTSTAMP_ENABLED;
	val |= tx_flag;
	//onic_write_reg(&adapter->hw, PTP_TSYNCTXCTL, val);

	/* enable/disable RX */
	val = onic_read_reg(&adapter->hw, PTP_TSYNCRXCTL);
	val &= ~(ONIC_PTP_RX_HWTSTAMP_ENABLED | ONIC_PTP_RX_HWTSTAMP_TYPE);
	val |= rx_flag;
	//onic_write_reg(&adapter->hw, PTP_TSYNCRXCTL, val);

	/* define which PTP packets are time stamped */

	adapter->hw_flag = adap_flag;

	/* clear TX/RX time stamp registers, just to be sure */


	return 0;
}

/**
 * onic_ptp_set_ts_config - user entry point for timestamp mode
 * @adapter: pointer to adapter struct
 * @ifr: ioctl data
 *
 * Set hardware to requested mode. If unsupported, return an error with no
 * changes. Otherwise, store the mode for future reference.
 */
int onic_ptp_set_ts_config(struct onic_private *adapter, struct ifreq *ifr)
{
	struct hwtstamp_config config;
	int err;

	if (copy_from_user(&config, ifr->ifr_data, sizeof(config)))
		return -EFAULT;

	err = onic_ptp_set_timestamp_mode(adapter, &config);
	if (err)
		return err;

	/* save these settings for future reference */
	memcpy(&adapter->tstamp_config, &config,
	       sizeof(adapter->tstamp_config));

	return copy_to_user(ifr->ifr_data, &config, sizeof(config)) ?
		-EFAULT : 0;
}


/**
 * onic_ptp_start_cyclecounter - create the cycle counter from hw
 * @adapter: pointer to the adapter structure
 *
 * This function should be called to set the proper values for the TIMINCA
 * register and tell the cyclecounter structure what the tick rate of SYSTIME
 * is. It does not directly modify SYSTIME registers or the timecounter
 * structure. It should be called whenever a new TIMINCA value is necessary,
 * such as during initialization or when the link speed changes.
 */
void onic_ptp_start_cyclecounter(struct onic_private *adapter)
{
	//struct onic_hardware *hw = &adapter->hw;
	struct cyclecounter cc;
	unsigned long flags;

	cc.mask = CLOCKSOURCE_MASK(64);
	cc.mult = 1;
	cc.shift = 0;

	cc.read = onic_ptp_read_hwtime;

	/* need lock to prevent incorrect read while modifying cyclecounter */
	spin_lock_irqsave(&adapter->tmreg_lock, flags);
	memcpy(&adapter->hw_cc, &cc, sizeof(adapter->hw_cc));
	spin_unlock_irqrestore(&adapter->tmreg_lock, flags);
}

/**
 * onic_ptp_init_systime - Initialize SYSTIME registers
 * @adapter: the ixgbe private board structure
 *
 * Initialize and start the SYSTIME registers.
 */
static void onic_ptp_init_systime(struct onic_private *adapter)
{
	struct onic_hardware *hw = &adapter->hw;

	/* Reset SYSTIME registers to 0 */
	onic_write_reg(hw, PTP_SYSTIMEL, 0);
	onic_write_reg(hw, PTP_SYSTIMEH, 0);

	/*FLUSH*/
	onic_read_reg(hw, PTP_SYSTIMEL);
	onic_read_reg(hw, PTP_SYSTIMEH);
}

/**
 * onic_ptp_reset
 * @adapter: the ixgbe private board structure
 *
 * When the MAC resets, all the hardware bits for timesync are reset. This
 * function is used to re-enable the device for PTP based on current settings.
 * We do lose the current clock time, so just reset the cyclecounter to the
 * system real clock time.
 *
 * This function will maintain hwtstamp_config settings, and resets the SDP
 * output if it was enabled.
 */
void onic_ptp_reset(struct onic_private *adapter)
{
	unsigned long flags;

	/* reset the hardware timestamping mode */
	onic_ptp_set_timestamp_mode(adapter, &adapter->tstamp_config);

	onic_ptp_start_cyclecounter(adapter); //设置cyclecounter和计数器递增频率和精度

	onic_ptp_init_systime(adapter);

	spin_lock_irqsave(&adapter->tmreg_lock, flags);
	timecounter_init(&adapter->hw_tc, &adapter->hw_cc,
			 ktime_to_ns(ktime_get_real()));
	spin_unlock_irqrestore(&adapter->tmreg_lock, flags);

}

void onic_ptp_init(struct onic_private *adapter)
{

    //printk("zc-%s-run\n",__func__);
	spin_lock_init(&adapter->tmreg_lock);

	/* obtain a PTP device, or re-use an existing device */
	if (onic_ptp_create_clock(adapter))
		return;

	INIT_WORK(&adapter->ptp_tx_work, onic_ptp_tx_hwtstamp_work);

	/* reset the PTP related hardware bits */
	onic_ptp_reset(adapter);

	return;

}

void onic_ptp_stop(struct onic_private *adapter)
{

    //printk("zc-%s-run\n",__func__);
	/* disable the PTP clock device */
	if (adapter->ptp_clock) {
		ptp_clock_unregister(adapter->ptp_clock);
		adapter->ptp_clock = NULL;
		dev_info(&adapter->pdev->dev, "removed PHC on %s\n", adapter->netdev->name);
	}

}
